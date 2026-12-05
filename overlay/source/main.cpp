#define TESLA_INIT_IMPL
#include <tesla.hpp>
#include "bridge.h"
#include "bitrate.h"
#include <cstdio>
#include <sys/stat.h>

namespace {

constexpr const char *kConfigDir  = "sdmc:/config/liteview";
constexpr const char *kConfigPath = "sdmc:/config/liteview/config.ini";

Service g_lvcap = {};
bool g_sd_mounted = false;

bool lvcapServiceExists() {
    SmServiceName name = smEncodeName(LV_CAP_SERVICE_NAME);
    u8 running = 0;
    Result rc = 0;
    if (hosversionAtLeast(12, 0, 0)) {
        rc = tipcDispatchInOut(smGetServiceSessionTipc(), 65100, name, running);
    } else {
        rc = serviceDispatchInOut(smGetServiceSession(), 65100, name, running);
    }
    return R_SUCCEEDED(rc) && running != 0;
}

bool lvcapEnsureConnected() {
    if (serviceIsActive(&g_lvcap)) return true;
    if (R_SUCCEEDED(smInitialize())) {
        Result rc = MAKERESULT(Module_Libnx, LibnxError_NotFound);
        if (lvcapServiceExists()) {
            rc = smGetService(&g_lvcap, LV_CAP_SERVICE_NAME);
        }
        smExit();
        return R_SUCCEEDED(rc) && serviceIsActive(&g_lvcap);
    }
    return false;
}

void sanitizeConfig(LvCapConfig &c) {
    c.enabled = c.enabled ? 1u : 0u;
    bool valid_res = (c.width == 1280 && c.height == 720) ||
                     (c.width == 1600 && c.height == 900) ||
                     (c.width == 1920 && c.height == 1080);
    if (!valid_res) {
        c.width = 1920u;
        c.height = 1080u;
    }
    c.bitrate_mbps = lv_bitrate_clamp(c.bitrate_mbps);
}

void loadConfigFromSd(LvCapConfig &cfg) {
    if (!g_sd_mounted) return;
    FILE *f = std::fopen(kConfigPath, "r");
    if (!f) return;
    LvCapConfig tmp = cfg;
    char line[64];
    while (std::fgets(line, sizeof(line), f)) {
        u32 val = 0;
        if (std::sscanf(line, "enabled=%u", &val) == 1) tmp.enabled = val;
        else if (std::sscanf(line, "width=%u", &val) == 1) tmp.width = val;
        else if (std::sscanf(line, "height=%u", &val) == 1) tmp.height = val;
        else if (std::sscanf(line, "bitrate=%u", &val) == 1) tmp.bitrate_mbps = val;
    }
    std::fclose(f);
    sanitizeConfig(tmp);
    cfg = tmp;
}

void saveConfigToSd(const LvCapConfig &cfg) {
    if (!g_sd_mounted) return;
    mkdir("sdmc:/config", 0777);
    mkdir(kConfigDir, 0777);
    FILE *f = std::fopen(kConfigPath, "w");
    if (!f) return;
    std::fprintf(f, "enabled=%u\nwidth=%u\nheight=%u\nbitrate=%u\n",
                 cfg.enabled, cfg.width, cfg.height, cfg.bitrate_mbps);
    std::fclose(f);
}

bool lvcapGetStatus(LvCapStatus &out) {
    if (!serviceIsActive(&g_lvcap) && !lvcapEnsureConnected()) return false;
    Result rc = serviceDispatchOut(&g_lvcap, LV_CAP_CMD_GET_STATUS, out);
    if (R_FAILED(rc)) {
        serviceClose(&g_lvcap);
        g_lvcap = {};
        return false;
    }
    return true;
}

bool lvcapSetConfig(const LvCapConfig &cfg) {
    if (!serviceIsActive(&g_lvcap) && !lvcapEnsureConnected()) return false;
    Result rc = serviceDispatchIn(&g_lvcap, LV_CAP_CMD_SET_CONFIG, cfg);
    if (R_FAILED(rc)) {
        serviceClose(&g_lvcap);
        g_lvcap = {};
        return false;
    }
    return true;
}

struct ResPreset {
    u32 w, h;
    const char *label;
};

constexpr ResPreset kResPresets[] = {
    { 1280,  720, "1280x720"  },
    { 1600,  900, "1600x900"  },
    { 1920, 1080, "1920x1080" },
};
constexpr int kNumRes = sizeof(kResPresets) / sizeof(kResPresets[0]);

constexpr u32 kBitrates[] = { 15, 20, 25, 30, 35, 40, 50, 60, 70, 80, 90, LV_BITRATE_MAX_MBPS };
constexpr int kNumBitrates = sizeof(kBitrates) / sizeof(kBitrates[0]);

int findResIdx(u32 w, u32 h) {
    for (int i = 0; i < kNumRes; i++) {
        if (kResPresets[i].w == w && kResPresets[i].h == h) return i;
    }
    return 2;
}

constexpr u32 nextBitrate(u32 mbps, int direction) {
    if (direction > 0) {
        for (u32 bitrate : kBitrates) if (bitrate > mbps) return bitrate;
        return kBitrates[0];
    }
    for (int i = kNumBitrates - 1; i >= 0; --i) if (kBitrates[i] < mbps) return kBitrates[i];
    return kBitrates[kNumBitrates - 1];
}

const char *sourceLabel(u32 src) {
    switch (src) {
    case LV_CAP_SRC_GAME: return "Game (NVENC)";
    case LV_CAP_SRC_MENU: return "Home / Menu";
    default:              return "Off";
    }
}

class LiteViewGui : public tsl::Gui {
public:
    LiteViewGui() = default;

    tsl::elm::Element *createUI() override {
        auto *frame = new tsl::elm::OverlayFrame("LiteView", "USB Display Output");
        auto *list = new tsl::elm::List();

        list->addItem(new tsl::elm::CategoryHeader("Output Settings"));

        m_toggle = new tsl::elm::ToggleListItem("Stream to Mac", m_cfg.enabled != 0);
        m_toggle->setStateChangedListener([this](bool state) {
            m_cfg.enabled = state ? 1u : 0u;
            applyConfig();
            m_ticks = 60;
        });
        list->addItem(m_toggle);

        m_resItem = new tsl::elm::ListItem("Resolution", "1920x1080");
        m_resItem->setClickListener([this](u64 keys) {
            int dir = 0;
            if (keys & (HidNpadButton_A | HidNpadButton_AnyRight)) dir = 1;
            else if (keys & HidNpadButton_AnyLeft) dir = -1;
            if (!dir) return false;
            int idx = (findResIdx(m_cfg.width, m_cfg.height) + dir + kNumRes) % kNumRes;
            m_cfg.width = kResPresets[idx].w;
            m_cfg.height = kResPresets[idx].h;
            applyConfig();
            updateLabels();
            return true;
        });
        list->addItem(m_resItem);

        m_bitrateItem = new tsl::elm::ListItem("Bitrate", "60 Mbit/s");
        m_bitrateItem->setClickListener([this](u64 keys) {
            int dir = 0;
            if (keys & (HidNpadButton_A | HidNpadButton_AnyRight)) dir = 1;
            else if (keys & HidNpadButton_AnyLeft) dir = -1;
            if (!dir) return false;
            m_cfg.bitrate_mbps = nextBitrate(m_cfg.bitrate_mbps, dir);
            applyConfig();
            updateLabels();
            return true;
        });
        list->addItem(m_bitrateItem);

        list->addItem(new tsl::elm::CategoryHeader("Live Telemetry"));
        m_statusItem = new tsl::elm::ListItem("Service", "Checking...");
        m_sourceItem = new tsl::elm::ListItem("Source", "-");
        m_statsItem  = new tsl::elm::ListItem("Stream", "-");
        list->addItem(m_statusItem);
        list->addItem(m_sourceItem);
        list->addItem(m_statsItem);

        frame->setContent(list);
        loadConfigFromSd(m_cfg);
        m_toggle->setState(m_cfg.enabled != 0);
        updateLabels();
        refreshFromService();
        return frame;
    }

    void update() override {
        if (++m_ticks >= 20) {
            m_ticks = 0;
            refreshFromService();
        }
    }

private:
    LvCapConfig m_cfg = { 1, 1920, 1080, LV_BITRATE_DEFAULT_MBPS };
    bool m_have_cfg = false;
    u32 m_ticks = 0;

    tsl::elm::ToggleListItem *m_toggle = nullptr;
    tsl::elm::ListItem *m_resItem = nullptr;
    tsl::elm::ListItem *m_bitrateItem = nullptr;
    tsl::elm::ListItem *m_statusItem = nullptr;
    tsl::elm::ListItem *m_sourceItem = nullptr;
    tsl::elm::ListItem *m_statsItem = nullptr;

    void applyConfig() {
        if (!lvcapSetConfig(m_cfg)) {
            saveConfigToSd(m_cfg);
        }
    }

    void updateLabels() {
        int r = findResIdx(m_cfg.width, m_cfg.height);
        if (m_resItem) m_resItem->setValue(kResPresets[r].label);
        if (m_bitrateItem) {
            char buf[32];
            std::snprintf(buf, sizeof(buf), "%u Mbit/s", m_cfg.bitrate_mbps);
            m_bitrateItem->setValue(buf);
        }
    }

    void refreshFromService() {
        LvCapStatus st{};
        if (!lvcapGetStatus(st)) {
            if (m_statusItem) m_statusItem->setValue("Sysmodule offline", true);
            if (m_sourceItem) m_sourceItem->setValue("-", true);
            if (m_statsItem)  m_statsItem->setValue("-", true);
            return;
        }
        if (!m_have_cfg) {
            m_cfg = { st.enabled, st.width, st.height, st.bitrate_mbps };
            m_have_cfg = true;
            if (m_toggle) m_toggle->setState(st.enabled != 0);
        } else {
            m_cfg = { st.enabled, st.width, st.height, st.bitrate_mbps };
        }
        updateLabels();

        if (m_statusItem) {
            m_statusItem->setValue(st.usb_connected ? "USB Connected" : "Waiting for Mac", !st.usb_connected);
        }
        if (m_sourceItem) {
            m_sourceItem->setValue(sourceLabel(st.source), st.source == LV_CAP_SRC_OFF);
        }
        if (m_statsItem) {
            char buf[48];
            std::snprintf(buf, sizeof(buf), "%u.%u fps | %llu f",
                          st.fps_x10 / 10u, st.fps_x10 % 10u,
                          (unsigned long long)st.frames_sent);
            m_statsItem->setValue(buf, st.fps_x10 == 0);
        }
    }
};

class LiteViewOverlay : public tsl::Overlay {
public:
    void initServices() override {
        g_sd_mounted = R_SUCCEEDED(fsdevMountSdmc());
    }

    void exitServices() override {
        if (serviceIsActive(&g_lvcap)) {
            serviceClose(&g_lvcap);
            g_lvcap = {};
        }
        if (g_sd_mounted) {
            fsdevUnmountAll();
            g_sd_mounted = false;
        }
    }

    std::unique_ptr<tsl::Gui> loadInitialGui() override {
        return initially<LiteViewGui>();
    }
};

} // namespace

int main(int argc, char **argv) {
    return tsl::loop<LiteViewOverlay>(argc, argv);
}
