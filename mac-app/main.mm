// Headphone Control - native macOS shell: WKWebView UI + libmdr engine (Sony headphone protocol).
// Everything runs on the main thread (libmdr's macOS Bluetooth backend delivers via the main run loop).
#import <Cocoa/Cocoa.h>
#import <WebKit/WebKit.h>
#import <CoreAudio/CoreAudio.h>
#include <mdr-c/Headphones.h>
#include <mdr-c/Connection.h>
#include <mdr-bt/ConnectionMacOS.h>
#include <algorithm>
#include <cstring>
#include <functional>
#include <string>
#include <vector>

// ---------------------------------------------------------------------------------------------------------------
// tiny JSON helpers
// ---------------------------------------------------------------------------------------------------------------
static std::string jesc(const std::string& s)
{
    std::string o = "\"";
    for (unsigned char c : s)
    {
        if (c == '"' || c == '\\') { o += '\\'; o += (char)c; }
        else if (c < 0x20) { char b[8]; snprintf(b, sizeof b, "\\u%04x", c); o += b; }
        else o += (char)c;
    }
    return o + "\"";
}
static std::string jb(bool b) { return b ? "true" : "false"; }

static bool ContainsNoCase(const std::string& h, const char* n)
{
    std::string a = h, b = n;
    for (auto& c : a) c = (char)tolower((unsigned char)c);
    for (auto& c : b) c = (char)tolower((unsigned char)c);
    return a.find(b) != std::string::npos;
}

static const char* EqName(MDREqualizerPreset id)
{
    switch (id)
    {
    case MDR_EQ_OFF: return "Off"; case MDR_EQ_ROCK: return "Rock"; case MDR_EQ_POP: return "Pop";
    case MDR_EQ_JAZZ: return "Jazz"; case MDR_EQ_DANCE: return "Dance"; case MDR_EQ_EDM: return "EDM";
    case MDR_EQ_R_AND_B_HIP_HOP: return "R&B / Hip-hop"; case MDR_EQ_ACOUSTIC: return "Acoustic";
    case MDR_EQ_BRIGHT: return "Bright"; case MDR_EQ_EXCITED: return "Excited"; case MDR_EQ_MELLOW: return "Mellow";
    case MDR_EQ_RELAXED: return "Relaxed"; case MDR_EQ_VOCAL: return "Vocal"; case MDR_EQ_TREBLE: return "Treble boost";
    case MDR_EQ_BASS: return "Bass boost"; case MDR_EQ_SPEECH: return "Speech"; case MDR_EQ_HEAVY: return "Heavy";
    case MDR_EQ_CLEAR: return "Clear"; case MDR_EQ_HARD: return "Hard"; case MDR_EQ_SOFT: return "Soft";
    case MDR_EQ_GAMING: return "Gaming"; case MDR_EQ_FPS_1: return "FPS 1"; case MDR_EQ_FPS_2: return "FPS 2";
    case MDR_EQ_FPS_3: return "FPS 3"; case MDR_EQ_CUSTOM: return "Custom";
    case MDR_EQ_USER_1: return "Custom 1"; case MDR_EQ_USER_2: return "Custom 2"; case MDR_EQ_USER_3: return "Custom 3";
    case MDR_EQ_USER_4: return "Custom 4"; case MDR_EQ_USER_5: return "Custom 5";
    default: return nullptr;
    }
}

static std::string Humanize(std::string key)
{
    auto p = key.rfind("_ELEM_");
    if (p != std::string::npos) key = key.substr(p + 6);
    static const struct { const char* k; const char* v; } known[] = {
        {"MULTIPOINT_SETTING", "Connect to 2 devices at once"},
        {"MULTIPOINT_SETTING_SUMMARY", "Keep two devices connected and hear whichever plays."},
        {"MULTIPOINT_SETTING_SUMMARY_LDAC_AVAILABLE", "Keep two devices connected. Turn off for best LDAC quality."},
        {"SIDETONE_SETTING", "Hear yourself on calls"},
        {"SIDETONE_SETTING_SUMMARY", "Lets you hear your own voice during calls."},
        {"TOUCH_PANEL_SETTING", "Touch controls"},
    };
    for (auto& e : known) if (key == e.k) return e.v;
    std::string o; bool ws = true;
    for (char c : key) { if (c == '_') { o += ' '; ws = true; continue; } o += (char)(ws ? toupper((unsigned char)c) : tolower((unsigned char)c)); ws = false; }
    return o;
}


// These headphones take their volume from the device that is playing (absolute volume), so changing only the
// headphone setting snaps back. When the Mac is playing to them, move the Mac's output volume as well.
static void SetMacVolumeIfOutput(const std::string& devName, double frac)
{
    if (devName.empty()) return;
    AudioObjectPropertyAddress a = {kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    AudioDeviceID d = 0; UInt32 sz = sizeof d;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, nullptr, &sz, &d) != noErr || !d) return;
    AudioObjectPropertyAddress na = {kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    CFStringRef nm = nullptr; sz = sizeof nm;
    if (AudioObjectGetPropertyData(d, &na, 0, nullptr, &sz, &nm) != noErr || !nm) return;
    std::string name = [(__bridge NSString*)nm UTF8String] ?: "";
    CFRelease(nm);
    if (!ContainsNoCase(name, devName.c_str()) && !ContainsNoCase(devName, name.c_str())) return;
    Float32 v = (Float32)std::min(1.0, std::max(0.0, frac));
    AudioObjectPropertyAddress va = {'vmvc', kAudioDevicePropertyScopeOutput, kAudioObjectPropertyElementMain};
    AudioObjectSetPropertyData(d, &va, 0, nullptr, sizeof v, &v);
}

// ---------------------------------------------------------------------------------------------------------------
// Engine
// ---------------------------------------------------------------------------------------------------------------
struct Engine
{
    enum St { IDLE, CONNECTING, INITIALIZING, READY } st = IDLE;
    MDRConnectionMacOS* mac = nullptr;
    MDRConnection* conn = nullptr;
    MDRHeadphones* H = nullptr;
    std::string addr, devName, error;
    int svc = 0;                       // 0: V2, 1: V1
    double deadline = 0, nextTry = 0;
    bool userPaused = false;
    bool dirtyUI = true;
    MDRHeadphonesSyncFlags pendingSync = 0;
    // ULT bass state (raw protocol, not exposed by libmdr)
    int ultMode = -1, ultPreset = 0; bool ultSeen = false;
    unsigned char ultBands[6] = {10, 10, 10, 10, 10, 10};
    std::vector<MDRDeviceInfo> scan;

    static double Now() { return CFAbsoluteTimeGetCurrent(); }

    void Start()
    {
        mac = mdrConnectionMacOSCreate();
        conn = mdrConnectionMacOSGet(mac);
        NSString* saved = [[NSUserDefaults standardUserDefaults] stringForKey:@"lastMac"];
        if (saved) addr = saved.UTF8String;
    }

    bool Feature(MDRFeature f)
    {
        MDRFeatureAvailability a = MDR_AVAILABILITY_UNKNOWN;
        return H && mdrHeadphonesGetFeature(H, f, &a) == MDR_RESULT_OK && a == MDR_AVAILABILITY_AVAILABLE;
    }
    std::string Text(MDRText t, uint32_t idx = 0)
    {
        uint32_t size = 0;
        if (!H || mdrHeadphonesGetText(H, t, idx, nullptr, &size) != MDR_RESULT_OK || size == 0) return {};
        std::vector<char> b(size);
        if (mdrHeadphonesGetText(H, t, idx, b.data(), &size) != MDR_RESULT_OK) return {};
        return std::string(b.data());
    }
    bool Value(MDRValue v, int32_t* out, uint32_t idx = 0) { return H && mdrHeadphonesGetValue(H, v, idx, out) == MDR_RESULT_OK; }

    void Teardown(const char* why = nullptr)
    {
        if (H) { mdrHeadphonesDestroy(H); H = nullptr; }
        if (conn) mdrConnectionDisconnect(conn);
        st = IDLE; ultSeen = false; ultMode = -1; pendingSync = 0;
        if (why) error = why;
        nextTry = Now() + 3.0;
        dirtyUI = true;
    }

    void RefreshScan()
    {
        MDRDeviceInfo* list = nullptr; int n = 0;
        scan.clear();
        if (mdrConnectionGetDevicesList(conn, &list, &n) == MDR_RESULT_OK && list)
        {
            for (int i = 0; i < n; i++) scan.push_back(list[i]);
            mdrConnectionFreeDevicesList(conn, &list);
        }
    }
    static bool LooksLikeHeadphones(const char* name)
    {
        std::string s = name;
        for (const char* k : {"ULT", "WH-", "WF-", "LinkBuds", "INZONE", "Sony", "XM4", "XM5", "XM6", "SRS-"})
            if (ContainsNoCase(s, k)) return true;
        return false;
    }

    void BeginConnect(const std::string& mac_)
    {
        if (st != IDLE) Teardown();
        addr = mac_; svc = 0; error.clear();
        Dial();
    }
    void Dial()
    {
        const char* uuid = svc == 0 ? MDR_SERVICE_UUID_V2 : MDR_SERVICE_UUID_V1;
        MDRResult r = mdrConnectionConnect(conn, addr.c_str(), uuid);
        if (r != MDR_RESULT_OK && r != MDR_RESULT_INPROGRESS) { NextService(); return; }
        st = CONNECTING; deadline = Now() + 20; dirtyUI = true;
    }
    void NextService()
    {
        mdrConnectionDisconnect(conn);
        if (svc == 0) { svc = 1; Dial(); return; }
        Teardown("Couldn't reach the headphones. Make sure they're on and connected in Bluetooth settings.");
    }

    void Create()
    {
        MDRProtocolVersion ver = svc == 0 ? MDR_PROTOCOL_V2 : MDR_PROTOCOL_V1;
        if (mdrHeadphonesCreate(MDR_ABI_VERSION, conn, ver, &H) != MDR_RESULT_OK) { Teardown("Couldn't start the headphone link."); return; }
        mdrDebugSetPacketCallback(H, &Engine::OnPacket, this);
        if (mdrHeadphonesRequestInit(H, MDR_HEADPHONES_INIT_DEFAULT) != MDR_RESULT_OK) { Teardown("Initialisation failed."); return; }
        st = INITIALIZING; devName.clear();
        [[NSUserDefaults standardUserDefaults] setObject:@(addr.c_str()) forKey:@"lastMac"];
    }

    // Parse raw frames for the ULT bass state (inquired type 0x03 on opcode 0x57 / 0x59).
    static void OnPacket(void* user, MDRPacketDirection dir, uint64_t, const unsigned char* f, int n)
    {
        auto* self = (Engine*)user;
        self->dirtyUI = true;
        if (dir != MDR_PACKET_DIRECTION_RX || n < 10) return;
        std::vector<unsigned char> in;
        for (int i = 1; i < n - 1; i++)
        {
            if (f[i] == 0x3D && i + 1 < n - 1) { in.push_back(f[i + 1] | 0x10); i++; }
            else in.push_back(f[i]);
        }
        if (in.size() < 8 || in[0] != 0x0C) return;
        const unsigned char* p = in.data() + 6;
        size_t len = in.size() - 7;
        if (len >= 5 && (p[0] == 0x57 || p[0] == 0x59) && p[1] == 0x03)
        {
            self->ultPreset = p[2]; self->ultMode = p[3]; self->ultSeen = true;
            for (int i = 0; i < 6 && 5 + i < (int)len; i++) self->ultBands[i] = p[5 + i];
        }
    }
    bool IsUlt() { return ContainsNoCase(devName, "ULT"); }
    void Raw(std::initializer_list<unsigned char> b)
    {
        std::vector<unsigned char> v(b);
        if (H) mdrDebugRequestCommand(H, v.data(), (uint32_t)v.size(), 12, MDR_TRUE);
    }
    void QueryUlt() { if (IsUlt()) Raw({0x56, 0x03}); }
    void SetUlt(int mode)
    {
        if (!IsUlt()) return;
        unsigned char* b = ultBands;
        Raw({0x58, 0x03, (unsigned char)ultPreset, (unsigned char)mode, 6, b[0], b[1], b[2], b[3], b[4], b[5]});
        ultMode = mode; ultSeen = true;
    }

    void Tick()
    {
        const double now = Now();
        if (st == IDLE)
        {
            if (!userPaused && now >= nextTry)
            {
                nextTry = now + 4.0;
                RefreshScan();
                dirtyUI = true;
                // Prefer the last used device, else the only headphone-looking device.
                std::string pick;
                for (auto& d : scan) if (!addr.empty() && addr == d.szDeviceMacAddress) pick = d.szDeviceMacAddress;
                if (pick.empty()) { int c = 0; for (auto& d : scan) if (LooksLikeHeadphones(d.szDeviceName)) { pick = d.szDeviceMacAddress; c++; } if (c != 1) pick.clear(); }
                if (!pick.empty()) { addr = pick; svc = 0; Dial(); }
            }
            return;
        }
        if (st == CONNECTING)
        {
            MDRResult r = mdrConnectionPoll(conn, 0);
            if (r == MDR_RESULT_OK) Create();
            else if (r == MDR_RESULT_INPROGRESS || r == MDR_RESULT_ERROR_TIMEOUT)
            {
                if (now > deadline) NextService();
            }
            else NextService();
            return;
        }
        // INITIALIZING / READY
        MDREvent ev = MDR_EVENT_NONE;
        if (mdrHeadphonesPoll(H, &ev) != MDR_RESULT_OK) { Teardown("Lost connection to the headphones."); return; }
        if (ev != MDR_EVENT_NONE) dirtyUI = true;
        switch (ev)
        {
        case MDR_EVENT_INITIALIZE_COMPLETE:
            pendingSync = MDR_HEADPHONES_SYNC_DEFAULT;
            break;
        case MDR_EVENT_NEED_SYNC: { MDRHeadphonesSyncFlags f = 0; if (mdrHeadphonesGetSync(H, &f) == MDR_RESULT_OK) pendingSync |= f; break; }
        case MDR_EVENT_SYNC_COMPLETE:
            if (st != READY) { st = READY; error.clear(); devName = Text(MDR_TEXT_MODEL_NAME); QueryUlt(); }
            break;
        default: break;
        }
        if (st == INITIALIZING && mdrHeadphonesIsReady(H) && devName.empty()) devName = Text(MDR_TEXT_MODEL_NAME);
        if (!mdrHeadphonesIsReady(H)) return;
        if (mdrHeadphonesIsDirty(H)) { if (mdrHeadphonesRequestCommit(H) != MDR_RESULT_OK) Teardown("Lost connection to the headphones."); }
        else if (pendingSync) { auto f = pendingSync; pendingSync = 0; if (mdrHeadphonesRequestSync(H, f) != MDR_RESULT_OK) Teardown("Lost connection to the headphones."); }
    }

    // ---------------- commands from the UI ----------------
    void SetNoise(int mode, int voice /* -1 keep */, int ambient /* -1 keep */)
    {
        MDRNoiseControl n{};
        if (mdrHeadphonesGetNoiseControl(H, MDR_PROPERTY_DESIRED, &n) != MDR_RESULT_OK) return;
        if (mode >= 0) n.mode = (MDRNoiseMode)mode;
        if (voice >= 0) n.focus_on_voice = voice ? MDR_TRUE : MDR_FALSE;
        if (ambient >= 0) n.ambient_level = (uint32_t)ambient;
        n.changing_asm_level = MDR_FALSE;
        int32_t lo = 0, hi = 20;
        Value(MDR_VALUE_AMBIENT_LEVEL_MIN, &lo); Value(MDR_VALUE_AMBIENT_LEVEL_MAX, &hi);
        if ((int32_t)n.ambient_level > hi) n.ambient_level = (uint32_t)hi;
        if (n.mode == MDR_NOISE_MODE_AMBIENT && (int32_t)n.ambient_level < lo) n.ambient_level = (uint32_t)lo;
        mdrHeadphonesSetNoiseControl(H, &n);
    }

    void Handle(NSDictionary* m)
    {
        NSString* cmd = m[@"cmd"];
        if (!cmd) return;
        if ([cmd isEqualToString:@"connect"]) { userPaused = false; BeginConnect([m[@"mac"] UTF8String]); return; }
        if ([cmd isEqualToString:@"reconnect"]) { Teardown(); nextTry = 0; userPaused = false; return; }
        if (st != READY && st != INITIALIZING) return;
        if (!H) return;
        auto B = [&](NSString* k) { return [m[k] boolValue]; };
        auto I = [&](NSString* k) { return [m[k] intValue]; };
        dirtyUI = true;
        if ([cmd isEqualToString:@"mode"]) SetNoise(I(@"mode"), m[@"voice"] ? (B(@"voice") ? 1 : 0) : -1, -1);
        else if ([cmd isEqualToString:@"ambient"]) SetNoise(-1, -1, I(@"value"));
        else if ([cmd isEqualToString:@"voice"]) SetNoise(-1, B(@"on") ? 1 : 0, -1);
        else if ([cmd isEqualToString:@"volume"])
        {
            int32_t lo = 0, hi = 30; Value(MDR_VALUE_PLAYBACK_VOLUME_MIN, &lo); Value(MDR_VALUE_PLAYBACK_VOLUME_MAX, &hi);
            int v = std::max((int)lo, std::min((int)hi, I(@"value")));
            mdrHeadphonesSetPlaybackVolume(H, (uint32_t)v);
            SetMacVolumeIfOutput(devName, (double)(v - lo) / std::max(1, (int)(hi - lo)));
        }
        else if ([cmd isEqualToString:@"play"])
        {
            NSString* a = m[@"action"]; MDRPlaybackCommand c{};
            c.action = [a isEqualToString:@"play"] ? MDR_PLAYBACK_PLAY : [a isEqualToString:@"pause"] ? MDR_PLAYBACK_PAUSE
                     : [a isEqualToString:@"next"] ? MDR_PLAYBACK_NEXT : MDR_PLAYBACK_PREVIOUS;
            mdrHeadphonesSendPlaybackCommand(H, &c);
        }
        else if ([cmd isEqualToString:@"speak"])
        {
            MDRSpeakToChat s{};
            if (Feature(MDR_FEATURE_SPEAK_TO_CHAT) && mdrHeadphonesGetSpeakToChat(H, MDR_PROPERTY_DESIRED, &s) == MDR_RESULT_OK)
            { s.enabled = B(@"on") ? MDR_TRUE : MDR_FALSE; mdrHeadphonesSetSpeakToChat(H, &s); }
        }
        else if ([cmd isEqualToString:@"eq"]) mdrHeadphonesSetEqualizerPreset(H, (MDREqualizerPreset)I(@"preset"));
        else if ([cmd isEqualToString:@"dsee"]) mdrHeadphonesSetDSEE(H, B(@"on") ? MDR_TRUE : MDR_FALSE);
        else if ([cmd isEqualToString:@"listening"])
        {
            MDRListening l{};
            if (mdrHeadphonesGetListening(H, MDR_PROPERTY_DESIRED, &l) == MDR_RESULT_OK) { l.mode = (MDRListeningMode)I(@"mode"); mdrHeadphonesSetListening(H, &l); }
        }
        else if ([cmd isEqualToString:@"ult"]) SetUlt(I(@"mode"));
        else if ([cmd isEqualToString:@"autoswitch"]) mdrHeadphonesSetSourceSwitchControl(H, B(@"on") ? MDR_TRUE : MDR_FALSE);
        else if ([cmd isEqualToString:@"autopause"])
        {
            MDRPower p{};
            if (mdrHeadphonesGetPower(H, MDR_PROPERTY_DESIRED, &p) == MDR_RESULT_OK) { p.auto_pause = B(@"on") ? MDR_TRUE : MDR_FALSE; p.shutdown_requested = MDR_FALSE; mdrHeadphonesSetPower(H, &p); }
        }
        else if ([cmd isEqualToString:@"voiceguide"])
        {
            MDRVoiceGuidance v{};
            if (mdrHeadphonesGetVoiceGuidance(H, MDR_PROPERTY_DESIRED, &v) == MDR_RESULT_OK) { v.enabled = B(@"on") ? MDR_TRUE : MDR_FALSE; mdrHeadphonesSetVoiceGuidance(H, &v); }
        }
        else if ([cmd isEqualToString:@"poweroff"])
        {
            MDRPower p{};
            if (mdrHeadphonesGetPower(H, MDR_PROPERTY_DESIRED, &p) == MDR_RESULT_OK) { p.shutdown_requested = MDR_TRUE; mdrHeadphonesSetPower(H, &p); }
        }
        else if ([cmd isEqualToString:@"playon"] || [cmd isEqualToString:@"pairconnect"])
        {
            std::string id = [m[@"mac"] UTF8String];
            MDRPairedDeviceAction a{};
            a.command = [cmd isEqualToString:@"playon"] ? MDR_PAIRED_DEVICE_SELECT_PLAYBACK : MDR_PAIRED_DEVICE_CONNECT;
            a.device_id = id.c_str(); a.device_id_size = (uint32_t)id.size();
            mdrHeadphonesSetPairedDevice(H, &a);
        }
        else if ([cmd isEqualToString:@"gs"])
        {
            MDRGeneralSetting s{};
            uint32_t idx = (uint32_t)I(@"index");
            if (mdrHeadphonesGetGeneralSetting(H, MDR_PROPERTY_DESIRED, idx, &s) == MDR_RESULT_OK)
            {
                if (m[@"on"]) s.boolean_value = B(@"on") ? MDR_TRUE : MDR_FALSE;
                if (m[@"option"]) s.list_value = (uint32_t)I(@"option");
                mdrHeadphonesSetGeneralSetting(H, &s);
            }
        }
        else if ([cmd isEqualToString:@"sync"]) { pendingSync = MDR_HEADPHONES_SYNC_DEFAULT; QueryUlt(); }
    }

    // ---------------- state -> JSON ----------------
    std::string StateJSON()
    {
        std::string j = "{";
        const char* status = st == READY ? "ready" : (st == IDLE ? "idle" : "connecting");
        j += "\"status\":" + jesc(status);
        j += ",\"error\":" + jesc(error);
        j += ",\"name\":" + jesc(devName.empty() ? "Headphones" : devName);
        if (st != READY)
        {
            j += ",\"scan\":[";
            bool first = true;
            for (auto& d : scan) { if (!first) j += ","; first = false; j += "{\"mac\":" + jesc(d.szDeviceMacAddress) + ",\"name\":" + jesc(d.szDeviceName) + "}"; }
            j += "]}";
            return j;
        }
        // battery
        uint32_t bc = 4; MDRBattery bats[4]{};
        if (mdrHeadphonesGetBatteries(H, bats, &bc) == MDR_RESULT_OK && bc > 0)
            j += ",\"battery\":" + std::to_string(bats[0].level_percent) + ",\"charging\":" + jb(bats[0].charging == MDR_CHARGING_YES);
        MDRModel mdl{};
        if (mdrHeadphonesGetModel(H, &mdl) == MDR_RESULT_OK)
        {
            const char* c = nullptr;
            switch (mdl.audio_codec) { case MDR_AUDIO_CODEC_SBC: c = "SBC"; break; case MDR_AUDIO_CODEC_AAC: c = "AAC"; break; case MDR_AUDIO_CODEC_LDAC: c = "LDAC"; break;
                case MDR_AUDIO_CODEC_APTX: c = "aptX"; break; case MDR_AUDIO_CODEC_APTX_HD: c = "aptX HD"; break; case MDR_AUDIO_CODEC_LC3: c = "LC3"; break; default: break; }
            if (c) j += ",\"codec\":" + jesc(c);
        }
        // playback
        MDRPlayback pb{};
        if (mdrHeadphonesGetPlayback(H, MDR_PROPERTY_CURRENT, &pb) == MDR_RESULT_OK)
        {
            int32_t lo = 0, hi = 30;
            Value(MDR_VALUE_PLAYBACK_VOLUME_MIN, &lo); Value(MDR_VALUE_PLAYBACK_VOLUME_MAX, &hi);
            j += ",\"playing\":" + jb(pb.status == MDR_PLAYBACK_PLAYING);
            j += ",\"volume\":{\"v\":" + std::to_string(pb.volume) + ",\"min\":" + std::to_string(lo) + ",\"max\":" + std::to_string(hi) + "}";
        }
        // noise
        j += ",\"features\":{\"nc\":" + jb(Feature(MDR_FEATURE_NOISE_CANCELLING)) + ",\"asm\":" + jb(Feature(MDR_FEATURE_AMBIENT_SOUND)) + ",\"shutdown\":" + jb(Feature(MDR_FEATURE_SHUTDOWN)) + "}";
        MDRNoiseControl n{};
        if (mdrHeadphonesGetNoiseControl(H, MDR_PROPERTY_CURRENT, &n) == MDR_RESULT_OK)
        {
            int32_t lo = 0, hi = 20; Value(MDR_VALUE_AMBIENT_LEVEL_MIN, &lo); Value(MDR_VALUE_AMBIENT_LEVEL_MAX, &hi);
            j += ",\"mode\":" + std::to_string((int)(n.mode == MDR_NOISE_MODE_CANCELLING ? 1 : n.mode == MDR_NOISE_MODE_AMBIENT ? 2 : n.mode == MDR_NOISE_MODE_OFF ? 0 : 1));
            j += ",\"voice\":" + jb(n.focus_on_voice != MDR_FALSE);
            j += ",\"ambient\":{\"v\":" + std::to_string(n.ambient_level) + ",\"min\":" + std::to_string(lo) + ",\"max\":" + std::to_string(hi) + "}";
        }
        MDRSpeakToChat stc{};
        if (Feature(MDR_FEATURE_SPEAK_TO_CHAT) && mdrHeadphonesGetSpeakToChat(H, MDR_PROPERTY_CURRENT, &stc) == MDR_RESULT_OK)
            j += ",\"stc\":" + jb(stc.enabled != MDR_FALSE);
        // ULT bass
        if (IsUlt()) j += ",\"ult\":{\"available\":" + jb(ultSeen) + ",\"mode\":" + std::to_string(ultMode < 0 ? 0 : ultMode) + "}";
        // EQ
        MDREqualizer eq{};
        if (Feature(MDR_FEATURE_EQUALIZER) && mdrHeadphonesGetEqualizer(H, MDR_PROPERTY_CURRENT, &eq) == MDR_RESULT_OK && eq.available != MDR_FALSE)
        {
            uint32_t cnt = 0; std::string arr;
            if (mdrHeadphonesGetEqualizerPresets(H, nullptr, &cnt) == MDR_RESULT_OK && cnt)
            {
                std::vector<MDREqualizerPreset> ids(cnt);
                if (mdrHeadphonesGetEqualizerPresets(H, ids.data(), &cnt) == MDR_RESULT_OK)
                    for (uint32_t i = 0; i < cnt; i++)
                    {
                        if (ids[i] == MDR_EQ_UNKNOWN) continue;
                        std::string nm = Text(MDR_TEXT_EQUALIZER_PRESET_NAME, i);
                        if (const char* f = EqName(ids[i])) nm = f;
                        if (nm.empty()) continue;
                        if (!arr.empty()) arr += ",";
                        arr += "{\"id\":" + std::to_string(ids[i]) + ",\"name\":" + jesc(nm) + "}";
                    }
            }
            j += ",\"eq\":{\"preset\":" + std::to_string(eq.preset) + ",\"presets\":[" + arr + "]}";
        }
        if (Feature(MDR_FEATURE_DSEE) && eq.dsee_available != MDR_FALSE) j += ",\"dseeAvail\":true,\"dsee\":" + jb(eq.dsee_enabled != MDR_FALSE);
        // listening mode
        if (Feature(MDR_FEATURE_LISTENING_MODE))
        {
            MDRListening l{};
            if (mdrHeadphonesGetListening(H, MDR_PROPERTY_CURRENT, &l) == MDR_RESULT_OK)
            {
                std::string opts = "{\"id\":0,\"name\":\"Standard\"}";
                if (Feature(MDR_FEATURE_LISTENING_BACKGROUND_MUSIC)) opts += ",{\"id\":1,\"name\":\"Background music\"}";
                if (Feature(MDR_FEATURE_LISTENING_CINEMA)) opts += ",{\"id\":2,\"name\":\"Cinema\"}";
                if (Feature(MDR_FEATURE_LISTENING_VOICE_BOOST)) opts += ",{\"id\":3,\"name\":\"Voice boost\"}";
                if (Feature(MDR_FEATURE_LISTENING_SOUND_LEAKAGE_REDUCTION)) opts += ",{\"id\":4,\"name\":\"Less sound leakage\"}";
                j += ",\"listening\":{\"mode\":" + std::to_string(l.mode) + ",\"options\":[" + opts + "]}";
            }
        }
        // devices
        if (Feature(MDR_FEATURE_PAIRED_DEVICE_MANAGEMENT))
        {
            uint32_t cnt = 0; std::string arr;
            if (mdrHeadphonesGetPairedDevices(H, nullptr, &cnt) == MDR_RESULT_OK && cnt)
            {
                std::vector<MDRPairedDevice> d(cnt);
                if (mdrHeadphonesGetPairedDevices(H, d.data(), &cnt) == MDR_RESULT_OK)
                    for (uint32_t i = 0; i < cnt; i++)
                    {
                        if (!arr.empty()) arr += ",";
                        arr += "{\"mac\":" + jesc(d[i].macAddress) + ",\"name\":" + jesc(d[i].name) + ",\"connected\":" + jb(d[i].connected != MDR_FALSE) + ",\"playing\":" + jb(d[i].playback_device != MDR_FALSE) + "}";
                    }
            }
            j += ",\"devices\":[" + arr + "]";
        }
        if (Feature(MDR_FEATURE_SOURCE_SWITCH_CONTROL))
        {
            MDRBoolean b = MDR_FALSE;
            if (mdrHeadphonesGetSourceSwitchControl(H, MDR_PROPERTY_CURRENT, &b) == MDR_RESULT_OK) j += ",\"autoSwitch\":" + jb(b != MDR_FALSE);
        }
        // power / voice guidance
        MDRPower pw{};
        if (Feature(MDR_FEATURE_AUTO_PAUSE) && mdrHeadphonesGetPower(H, MDR_PROPERTY_CURRENT, &pw) == MDR_RESULT_OK) j += ",\"autoPause\":" + jb(pw.auto_pause != MDR_FALSE);
        MDRVoiceGuidance vg{};
        if (Feature(MDR_FEATURE_VOICE_GUIDANCE) && mdrHeadphonesGetVoiceGuidance(H, MDR_PROPERTY_CURRENT, &vg) == MDR_RESULT_OK) j += ",\"voiceGuidance\":" + jb(vg.enabled != MDR_FALSE);
        // general settings (this is where Multipoint lives)
        if (Feature(MDR_FEATURE_GENERAL_SETTINGS))
        {
            uint32_t cnt = 0; std::string arr;
            if (mdrHeadphonesGetGeneralSettingInfo(H, nullptr, &cnt) == MDR_RESULT_OK && cnt)
            {
                std::vector<MDRGeneralSettingInfo> infos(cnt);
                if (mdrHeadphonesGetGeneralSettingInfo(H, infos.data(), &cnt) == MDR_RESULT_OK)
                    for (uint32_t i = 0; i < cnt; i++)
                    {
                        auto& in = infos[i];
                        if (in.type != MDR_GENERAL_SETTING_BOOLEAN && in.type != MDR_GENERAL_SETTING_LIST) continue;
                        MDRGeneralSetting s{};
                        if (mdrHeadphonesGetGeneralSetting(H, MDR_PROPERTY_CURRENT, in.index, &s) != MDR_RESULT_OK) continue;
                        bool key = in.text_is_key != MDR_FALSE;
                        std::string subj = Text(MDR_TEXT_GENERAL_SETTING_SUBJECT, in.index), summ = Text(MDR_TEXT_GENERAL_SETTING_SUMMARY, in.index);
                        if (key || subj.empty()) subj = Humanize(subj.empty() ? "Setting" : subj);
                        if (key && !summ.empty()) summ = Humanize(summ);
                        if (!arr.empty()) arr += ",";
                        arr += "{\"index\":" + std::to_string(in.index) + ",\"name\":" + jesc(subj) + ",\"summary\":" + jesc(summ) + ",\"writable\":" + jb(in.writable != MDR_FALSE);
                        if (in.type == MDR_GENERAL_SETTING_BOOLEAN) arr += ",\"type\":\"bool\",\"value\":" + jb(s.boolean_value != MDR_FALSE);
                        else
                        {
                            arr += ",\"type\":\"list\",\"value\":" + std::to_string(s.list_value) + ",\"options\":[";
                            for (uint32_t o = 0; o < in.option_count; o++)
                            {
                                uint32_t oi = MDR_GENERAL_SETTING_OPTION_INDEX(in.index, o);
                                int32_t isKey = 0; Value(MDR_VALUE_GENERAL_SETTING_OPTION_TEXT_IS_KEY, &isKey, oi);
                                std::string t = Text(MDR_TEXT_GENERAL_SETTING_OPTION_SUBJECT, oi);
                                if (isKey || t.empty()) t = Humanize(t.empty() ? "Option" : t);
                                if (o) arr += ",";
                                arr += jesc(t);
                            }
                            arr += "]";
                        }
                        arr += "}";
                    }
            }
            j += ",\"general\":[" + arr + "]";
        }
        j += "}";
        return j;
    }
};

// ---------------------------------------------------------------------------------------------------------------
// App
// ---------------------------------------------------------------------------------------------------------------
@interface AppDelegate : NSObject <NSApplicationDelegate, WKScriptMessageHandler, NSWindowDelegate>
@property(strong) NSWindow* window;
@property(strong) WKWebView* web;
@property(strong) NSTimer* timer;
@property(strong) WKWebView* mini;
@property(strong) NSStatusItem* status;
@property(strong) NSPopover* pop;
@end

static Engine gEngine;
static std::string gLastJSON;
static double gLastPush = 0;

@implementation AppDelegate
- (void)applicationDidFinishLaunching:(NSNotification*)n
{
    NSRect frame = NSMakeRect(0, 0, 1040, 800);
    self.window = [[NSWindow alloc] initWithContentRect:frame
                                              styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable | NSWindowStyleMaskFullSizeContentView
                                                backing:NSBackingStoreBuffered defer:NO];
    self.window.titlebarAppearsTransparent = YES;
    self.window.titleVisibility = NSWindowTitleHidden;
    self.window.movableByWindowBackground = YES;
    self.window.backgroundColor = [NSColor colorWithRed:0.04 green:0.04 blue:0.07 alpha:1];
    self.window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    self.window.minSize = NSMakeSize(420, 560);
    self.window.delegate = self;
    [self.window setFrameAutosaveName:@"MainWindow"];
    [self.window center];

    WKWebViewConfiguration* cfg = [[WKWebViewConfiguration alloc] init];
    [cfg.userContentController addScriptMessageHandler:self name:@"mdr"];
    self.web = [[WKWebView alloc] initWithFrame:frame configuration:cfg];
    self.web.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [self.web setValue:@NO forKey:@"drawsBackground"];
    self.window.contentView = self.web;
    NSURL* ui = [[NSBundle mainBundle] URLForResource:@"ui" withExtension:@"html"];
    [self.web loadFileURL:ui allowingReadAccessToURL:[ui URLByDeletingLastPathComponent]];
    [self.window makeKeyAndOrderFront:nil];

    // Menu bar control panel
    WKWebViewConfiguration* cfg2 = [[WKWebViewConfiguration alloc] init];
    [cfg2.userContentController addScriptMessageHandler:self name:@"mdr"];
    self.mini = [[WKWebView alloc] initWithFrame:NSMakeRect(0, 0, 420, 640) configuration:cfg2];
    [self.mini setValue:@NO forKey:@"drawsBackground"];
    NSURL* mu = [NSURL URLWithString:[ui.absoluteString stringByAppendingString:@"?mini"]];
    [self.mini loadFileURL:mu allowingReadAccessToURL:[ui URLByDeletingLastPathComponent]];
    NSViewController* vc = [[NSViewController alloc] init];
    vc.view = self.mini;
    self.pop = [[NSPopover alloc] init];
    self.pop.contentViewController = vc;
    self.pop.contentSize = NSMakeSize(420, 640);
    self.pop.behavior = NSPopoverBehaviorTransient;
    self.pop.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    self.status = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    NSImage* ic = [NSImage imageWithSystemSymbolName:@"headphones" accessibilityDescription:@"Headphones"];
    self.status.button.image = ic;
    self.status.button.target = self;
    self.status.button.action = @selector(togglePop:);

    gEngine.Start();
    self.timer = [NSTimer timerWithTimeInterval:0.02 target:self selector:@selector(tick) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:self.timer forMode:NSRunLoopCommonModes];
}
- (void)togglePop:(id)sender
{
    if (self.pop.shown) [self.pop close];
    else { [self.pop showRelativeToRect:self.status.button.bounds ofView:self.status.button preferredEdge:NSRectEdgeMinY]; [NSApp activateIgnoringOtherApps:YES]; }
}
- (BOOL)applicationShouldHandleReopen:(NSApplication*)app hasVisibleWindows:(BOOL)flag
{
    [self.window makeKeyAndOrderFront:nil];
    return YES;
}
- (void)tick
{
    gEngine.Tick();
    double now = CFAbsoluteTimeGetCurrent();
    if ((gEngine.dirtyUI && now - gLastPush > 0.05) || now - gLastPush > 1.0)
    {
        gEngine.dirtyUI = false; gLastPush = now;
        std::string j = gEngine.StateJSON();
        if (j != gLastJSON)
        {
            gLastJSON = j;
            NSString* js = [NSString stringWithFormat:@"window.onState&&window.onState(%s)", j.c_str()];
            [self.web evaluateJavaScript:js completionHandler:nil];
            [self.mini evaluateJavaScript:js completionHandler:nil];
        }
    }
}
- (void)userContentController:(WKUserContentController*)c didReceiveScriptMessage:(WKScriptMessage*)msg
{
    if ([msg.body isKindOfClass:[NSDictionary class]]) { gEngine.Handle(msg.body); gLastPush = 0; }
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication*)a { return NO; }
- (void)applicationWillTerminate:(NSNotification*)n { gEngine.Teardown(); }
@end

int main(int argc, const char* argv[])
{
    @autoreleasepool
    {
        NSApplication* app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        AppDelegate* d = [[AppDelegate alloc] init];
        app.delegate = d;
        // Minimal menu so Cmd-Q / Cmd-W / Cmd-C work.
        NSMenu* bar = [[NSMenu alloc] init];
        NSMenuItem* appItem = [[NSMenuItem alloc] init]; [bar addItem:appItem];
        NSMenu* appMenu = [[NSMenu alloc] init];
        [appMenu addItemWithTitle:@"Quit Headphone Control" action:@selector(terminate:) keyEquivalent:@"q"];
        appItem.submenu = appMenu;
        NSMenuItem* winItem = [[NSMenuItem alloc] init]; [bar addItem:winItem];
        NSMenu* winMenu = [[NSMenu alloc] initWithTitle:@"Window"];
        [winMenu addItemWithTitle:@"Close" action:@selector(performClose:) keyEquivalent:@"w"];
        [winMenu addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
        winItem.submenu = winMenu;
        app.mainMenu = bar;
        [app activateIgnoringOtherApps:YES];
        [app run];
    }
    return 0;
}
