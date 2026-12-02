module gui_main;

// ============================================================================
// /usr/bin/mech-bob-gui — Native GTK3 + Cairo Magistrate Desktop Deck & Applet
// Pure compiled Dlang + dynamic C ABI (`libgtk-3.so.0`, `libcairo.so.2`, and
// optional `libayatana-appindicator3.so.1`). Zero Electron, zero WebKit,
// zero Python, Goldmont SSE4.2 clean (`0` AVX/AVX2/FMA/BMI1/BMI2/LZCNT).
// ============================================================================

import core.stdc.math : cos, fabs, sin;
import core.stdc.stdio : printf, fprintf, stderr;
import core.time : MonoTime;
import std.conv : to;
import std.file : exists, thisExePath;
import std.format : format;
import std.path : dirName, buildPath;
import std.string : strip, indexOf, startsWith, toLower, toUpper, toStringz, fromStringz;

import gui.gtk3_dyn;
import gui.ipc_single;
import gui.bob_client;

enum string BOB_GUI_VERSION = "0.7.4";
enum double TWO_PI = 6.28318530717958647692;

private ulong nowMonoMs() nothrow {
    try {
        return cast(ulong)MonoTime.currTime.ticks * 1_000UL / cast(ulong)MonoTime.ticksPerSecond;
    } catch (Throwable) {
        return 0;
    }
}

private string buildGuiHelpText() pure nothrow @safe {
    return
        "Usage: mech-bob-gui [options]\n\n" ~
        "Native GTK3 + Cairo Magistrate Desktop Deck & Panel Applet for Mech-Bob.\n\n" ~
        "Options:\n" ~
        "  --minimized, --tray   Start hidden in top-bar/system-tray panel applet (0.5 Hz idle)\n" ~
        "  --no-tray             Disable panel applet and exit cleanly when window closes\n" ~
        "  --toggle              Toggle visibility of an already-running mech-bob-gui window\n" ~
        "  --deck                Present window focused on the 1..9 Station Command Deck\n" ~
        "  --toggle-mic          Toggle microphone mute on running GUI / bobd and exit\n" ~
        "  --order-66            Trigger immediate fleet Protocol ORDER_66 lockdown and exit\n" ~
        "  -v, --version         Print version and exit 0 (headless-safe)\n" ~
        "  -h, --help            Show this help text and exit 0 (headless-safe)\n";
}

private immutable string DARK_SLATE_CSS = `
window, .bob-root {
    background-color: #0d1117;
    color: #e6edf3;
    font-family: "Inter", "Cantarell", "DejaVu Sans", sans-serif;
    font-size: 13px;
}
window.popup, .popup, menu, menubar, menuitem, menuitem label, cellview, popover, combobox window, combobox window.popup, treeview.view {
    background-color: #161b22;
    color: #e6edf3;
}
menuitem {
    padding: 8px 14px;
    min-height: 34px;
}
menuitem:hover, menuitem:selected, treeview.view:hover, treeview.view:selected {
    background-color: #1f6feb;
    color: #ffffff;
}
.hdr-bar {
    background-color: #161b22;
    border-bottom: 1px solid #30363d;
    padding: 8px 12px;
}
.siri-strip {
    background-color: #0f1722;
    border-bottom: 1px solid #1e2d3d;
    padding: 6px 12px;
}
.siri-strip-awake {
    background-color: #092235;
    border-bottom: 2px solid #38bdf8;
    padding: 6px 12px;
}
.siri-strip-saygo {
    background-color: #271c09;
    border-bottom: 2px solid #f59e0b;
    padding: 6px 12px;
}
.siri-state-lbl {
    font-weight: 800;
    font-size: 12.5px;
    color: #7dd3fc;
}
.siri-transcript-lbl {
    font-size: 12px;
    color: #cbd5e1;
}
.nav-bar {
    background-color: #11161d;
    border-bottom: 1px solid #262c36;
    padding: 6px 12px;
}
.card-box {
    background-color: #161b22;
    border: 1px solid #30363d;
    border-radius: 8px;
    padding: 10px 12px;
}
.card-proactive {
    background-color: #241a0b;
    border: 1px solid #f59e0b;
    border-radius: 8px;
    padding: 10px 12px;
}
.card-error {
    background-color: #281114;
    border: 1px solid #ef4444;
    border-radius: 8px;
    padding: 10px 12px;
}
.saygo-banner {
    background-color: #271c09;
    border: 2px solid #f59e0b;
    border-radius: 8px;
    padding: 8px 12px;
}
.title-lbl {
    font-weight: 800;
    font-size: 14px;
    color: #38bdf8;
}
.ring-state-lbl {
    font-weight: 800;
    font-size: 11px;
    color: #e6edf3;
}
.muted-lbl {
    color: #8b949e;
    font-size: 11.5px;
}
.proof-lbl {
    color: #7dd3fc;
    font-family: "JetBrains Mono", "DejaVu Sans Mono", monospace;
    font-size: 11px;
}
.pill-online {
    background-color: rgba(34, 197, 94, 0.16);
    border: 1px solid #22c55e;
    color: #4ade80;
    border-radius: 999px;
    padding: 4px 10px;
    font-weight: 800;
    font-size: 11px;
}
.pill-offline {
    background-color: rgba(245, 158, 11, 0.14);
    border: 1px solid #f59e0b;
    color: #fbbf24;
    border-radius: 999px;
    padding: 4px 10px;
    font-weight: 800;
    font-size: 11px;
}
button, combobox button, entry {
    min-height: 48px;
    background-image: none;
    background-color: #1c232d;
    color: #e6edf3;
    border: 1px solid #374151;
    border-radius: 7px;
    padding: 6px 12px;
    font-weight: 700;
}
button:hover {
    background-color: #253040;
    border-color: #38bdf8;
}
entry {
    background-color: #090d13;
    padding: 6px 12px;
}
entry:focus {
    border-color: #38bdf8;
}
button.tab-active {
    background-color: #13293d;
    border: 2px solid #38bdf8;
    color: #7dd3fc;
}
button.mod-pill {
    min-height: 44px;
    padding: 4px 14px;
}
button.mod-active {
    background-color: #122b40;
    border: 2px solid #38bdf8;
    color: #f8fafc;
}
button.btn-cyan {
    background-color: #0f3452;
    border: 1px solid #38bdf8;
    color: #e0f2fe;
}
button.btn-go {
    min-height: 50px;
    background-color: #15803d;
    border: 2px solid #22c55e;
    color: #ffffff;
    font-weight: 800;
}
button.btn-go:hover {
    background-color: #16a34a;
}
button.btn-amber {
    min-height: 50px;
    background-color: #92400e;
    border: 2px solid #f59e0b;
    color: #fef3c7;
    font-weight: 800;
}
button.btn-danger {
    background-color: #991b1b;
    border: 2px solid #ef4444;
    color: #fee2e2;
    font-weight: 800;
}
button.btn-danger-armed {
    background-color: #dc2626;
    border: 2px solid #fde047;
    color: #ffffff;
    font-weight: 900;
}
button.btn-muted {
    background-color: #78350f;
    border: 2px solid #f59e0b;
    color: #fde68a;
}
button.btn-ptt-live {
    background-color: #0c4a6e;
    border: 2px solid #38bdf8;
    color: #7dd3fc;
}
button.deck-tile {
    min-height: 104px;
    background-color: #141b24;
    border: 2px solid #2b384b;
    border-radius: 9px;
    padding: 10px 12px;
}
button.deck-tile:hover {
    background-color: #1b2533;
    border-color: #38bdf8;
}
button.deck-tile-host {
    border-left: 5px solid #38bdf8;
}
button.deck-tile-act {
    border-left: 5px solid #f59e0b;
}
button.deck-tile-armed {
    background-color: #3b2609;
    border: 2px solid #fbbf24;
    color: #fef3c7;
}
button.deck-tile-empty {
    background-color: #0f141b;
    border: 1px solid #1e2631;
    color: #4b5563;
}
`;

enum RingVisualMode : ubyte {
    OFFLINE        = 0,
    READY          = 1,
    LISTENING      = 2,
    SPEAKING       = 3,
    SAY_GO_STAGED  = 4,
    ORDER66_LOCKED = 5
}

final class BobGuiApp {
    BobDaemonClient      client;
    SingleInstanceServer ipcServer;
    bool                 enableTray = true;
    bool                 startMinimized = false;

    // Live State
    GuiBobStatus         status;
    GuiDeckSnapshot      deck;
    GuiStationRow[]      stations;
    GuiFeedCard[]        feedCards;
    ulong                eventSeq = 0;
    RingVisualMode       ringMode = RingVisualMode.OFFLINE;

    string               selectedModule = "ALL";
    ulong                order66ArmExpiresMs = 0;
    ulong                lastStationsPollMs = 0;
    ulong                lastDeckPollMs = 0;
    ulong                lastRenderedDeckSeq = ulong.max;
    int                  lastRenderedArmedSlot = -999;
    bool                 lastRenderedDaemonOnline = false;
    RingVisualMode       lastDrawnRingMode = cast(RingVisualMode)255;
    double               lastDrawnOrbDbfs = -999.0;
    uint                 pollTimerId = 0;
    uint                 currentPollIntervalMs = 0;
    double               siriPulsePhase = 0.0;
    bool                 suppressSignals = false;
    string               lastIndicatorIcon = "";

    // Top-level GTK widgets
    GtkWidget*           window;
    GtkWidget*           ringCanvas;
    GtkWidget*           ringStateLbl;
    GtkWidget*           stationCombo;
    GtkWidget*           stationReachLbl;
    GtkWidget*           micStatusLbl;
    GtkWidget*           micMuteBtn;
    GtkWidget*           pttBtn;
    GtkWidget*           order66Btn;

    // Always-Visible Siri Voice & Live Transcript Strip
    GtkWidget*           siriStripBox;
    GtkWidget*           siriOrbCanvas;
    GtkWidget*           siriStateLbl;
    GtkWidget*           siriTranscriptLbl;
    GtkWidget*           osMicFixBtn;
    GtkWidget*           siriGoBtn;
    GtkWidget*           siriCancelBtn;

    // View switcher & Stack
    GtkWidget*           tabDeckBtn;
    GtkWidget*           tabConsoleBtn;
    GtkWidget*           tabStationsBtn;
    GtkWidget*           mainStack;

    // View 1: Command Deck
    GtkWidget*[5]        modButtons;
    GtkWidget*           deckPageLbl;
    GtkWidget*           portalBtn;
    GtkWidget*[9]        tileButtons;
    GtkWidget*[9]        tileTitleLbls;
    GtkWidget*[9]        tileMetaLbls;
    int[9]               tileSlotNums;

    // View 2: Console & Proof Feed
    GtkWidget*           consoleActionRow;
    GtkWidget*           consoleConfirmBtn;
    GtkWidget*           consoleAbortBtn;
    GtkWidget*           feedListBox;
    GtkWidget*           cmdEntry;
    GtkWidget*           footerStatusLbl;

    // View 3: Stations & Audio
    GtkWidget*           stationsListBox;
    StationButtonCtx[]   stationBtnCtxRoots;
    GtkWidget*           pairAliasEntry;
    GtkWidget*           pairHostEntry;
    GtkWidget*           pairPinEntry;
    GtkWidget*           pairFeedbackLbl;
    GtkWidget*[3]        micPillBtns;
    GtkWidget*           audioMicMuteBtn;
    GtkWidget*[2]        voicePillBtns;
    GtkWidget*           ttsMuteBtn;

    // Panel Indicator
    AppIndicator*        indicator = null;
    GtkWidget*           trayMenu = null;
    GtkWidget*           trayOpenItem = null;
    GtkWidget*           trayMicMuteItem = null;
    GtkWidget*           trayOrder66Item = null;

    this(BobDaemonClient cl, SingleInstanceServer ipc, bool tray, bool minimized) {
        client         = cl;
        ipcServer      = ipc;
        enableTray     = tray;
        startMinimized = minimized;
    }

    private string resolveIconThemeDir() {
        try {
            string exeDir = dirName(thisExePath());
            string repoShare = buildPath(exeDir, "../share/icons/hicolor/scalable/apps");
            if (exists(buildPath(repoShare, "mech-bob.svg"))) return repoShare;
        } catch (Throwable) {}
        if (exists("/usr/share/icons/hicolor/scalable/apps/mech-bob.svg")) {
            return "/usr/share/icons/hicolor/scalable/apps";
        }
        return "";
    }

    void buildUi() {
        g_set_prgname("mech-bob");
        g_set_application_name("Mech-Bob");

        auto screen = gdk_screen_get_default();
        if (screen !is null) {
            auto css = gtk_css_provider_new();
            gtk_css_provider_load_from_data(css, DARK_SLATE_CSS.ptr, cast(ptrdiff_t)DARK_SLATE_CSS.length, null);
            gtk_style_context_add_provider_for_screen(screen, css, GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
        }

        auto iconTheme = gtk_icon_theme_get_default();
        string iconDir = resolveIconThemeDir();
        if (iconTheme !is null && iconDir.length > 0) {
            gtk_icon_theme_append_search_path(iconTheme, iconDir.toStringz());
        }

        window = gtk_window_new(GTK_WINDOW_TOPLEVEL);
        gtk_window_set_title(cast(GtkWindow*)window, "Mech-Bob v0.7.4 — Magistrate & Siri Station Command Deck");
        gtk_window_set_default_size(cast(GtkWindow*)window, 1120, 720);
        gtk_window_set_wmclass(cast(GtkWindow*)window, "mech-bob", "Mech-Bob");
        gtk_window_set_icon_name(cast(GtkWindow*)window, "mech-bob");
        addCssClass(window, "bob-root");

        connectSignal(window, "delete-event", cast(GCallback)&onWindowDeleteEvent, cast(gpointer)this);

        auto rootVBox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
        gtk_container_add(cast(GtkContainer*)window, rootVBox);

        // ====================================================================
        // 1. Top Tactical Header Bar
        // ====================================================================
        auto hdrBox = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 10);
        addCssClass(hdrBox, "hdr-bar");
        gtk_box_pack_start(cast(GtkBox*)rootVBox, hdrBox, 0, 1, 0);

        ringCanvas = gtk_drawing_area_new();
        gtk_widget_set_size_request(ringCanvas, 56, 56);
        connectSignal(ringCanvas, "draw", cast(GCallback)&onRingDraw, cast(gpointer)this);
        gtk_box_pack_start(cast(GtkBox*)hdrBox, ringCanvas, 0, 0, 0);

        auto brandVBox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 2);
        auto brandTitle = gtk_label_new("B.O.B. MAGISTRATE");
        gtk_label_set_xalign(cast(GtkLabel*)brandTitle, 0.0f);
        addCssClass(brandTitle, "title-lbl");
        ringStateLbl = gtk_label_new("CONNECTING...");
        gtk_label_set_xalign(cast(GtkLabel*)ringStateLbl, 0.0f);
        addCssClass(ringStateLbl, "ring-state-lbl");
        gtk_box_pack_start(cast(GtkBox*)brandVBox, brandTitle, 0, 0, 2);
        gtk_box_pack_start(cast(GtkBox*)brandVBox, ringStateLbl, 0, 0, 0);
        gtk_box_pack_start(cast(GtkBox*)hdrBox, brandVBox, 0, 0, 4);

        // Paired Station Focus Selector + ONLINE/OFFLINE Pill
        stationCombo = gtk_combo_box_text_new();
        gtk_widget_set_size_request(stationCombo, 210, 48);
        gtk_combo_box_text_append(cast(GtkComboBoxText*)stationCombo, "local", "Station: local (127.0.0.1)");
        gtk_combo_box_set_active_id(cast(GtkComboBox*)stationCombo, "local");
        connectSignal(stationCombo, "changed", cast(GCallback)&onHeaderStationChanged, cast(gpointer)this);
        gtk_box_pack_start(cast(GtkBox*)hdrBox, stationCombo, 0, 0, 4);

        stationReachLbl = gtk_label_new("LOCAL");
        addCssClass(stationReachLbl, "pill-online");
        gtk_box_pack_start(cast(GtkBox*)hdrBox, stationReachLbl, 0, 0, 2);

        // Spacer
        auto spacer = gtk_label_new("");
        gtk_widget_set_hexpand(spacer, 1);
        gtk_box_pack_start(cast(GtkBox*)hdrBox, spacer, 1, 1, 0);

        // Live Microphone Bar (Mode + MUTE MIC + Tap-to-Talk PUSH TO TALK)
        micStatusLbl = gtk_label_new("MIC: AUTO");
        addCssClass(micStatusLbl, "muted-lbl");
        gtk_box_pack_start(cast(GtkBox*)hdrBox, micStatusLbl, 0, 0, 4);

        micMuteBtn = gtk_button_new_with_label("MUTE MIC");
        gtk_widget_set_size_request(micMuteBtn, 118, 48);
        connectSignal(micMuteBtn, "clicked", cast(GCallback)&onMicMuteClicked, cast(gpointer)this);
        gtk_box_pack_start(cast(GtkBox*)hdrBox, micMuteBtn, 0, 0, 0);

        pttBtn = gtk_button_new_with_label("PUSH TO TALK");
        gtk_widget_set_size_request(pttBtn, 148, 48);
        connectSignal(pttBtn, "clicked", cast(GCallback)&onPttClicked, cast(gpointer)this);
        gtk_box_pack_start(cast(GtkBox*)hdrBox, pttBtn, 0, 0, 0);

        // Guarded ORDER 66 / UNLOCK Button
        order66Btn = gtk_button_new_with_label("ORDER 66");
        gtk_widget_set_size_request(order66Btn, 152, 48);
        addCssClass(order66Btn, "btn-danger");
        connectSignal(order66Btn, "clicked", cast(GCallback)&onOrder66OrUnlockClicked, cast(gpointer)this);
        gtk_box_pack_end(cast(GtkBox*)hdrBox, order66Btn, 0, 0, 0);

        // ====================================================================
        // 1b. Always-Visible Siri Voice & Live Transcript Strip (Across All Tabs)
        // ====================================================================
        siriStripBox = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 12);
        addCssClass(siriStripBox, "siri-strip");
        gtk_box_pack_start(cast(GtkBox*)rootVBox, siriStripBox, 0, 1, 0);

        siriOrbCanvas = gtk_drawing_area_new();
        gtk_widget_set_size_request(siriOrbCanvas, 206, 48);
        gtk_widget_add_events(siriOrbCanvas, GDK_BUTTON_PRESS_MASK);
        gtk_widget_set_tooltip_text(siriOrbCanvas, "Tap Siri Orb or say 'Hey Bob' to speak a command");
        connectSignal(siriOrbCanvas, "draw", cast(GCallback)&onSiriOrbDraw, cast(gpointer)this);
        connectSignal(siriOrbCanvas, "button-press-event", cast(GCallback)&onSiriOrbPress, cast(gpointer)this);
        gtk_box_pack_start(cast(GtkBox*)siriStripBox, siriOrbCanvas, 0, 0, 0);

        auto siriTextVBox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 2);
        gtk_widget_set_hexpand(siriTextVBox, 1);

        siriStateLbl = gtk_label_new("STARTING USER PIPEWIRE VOICE ENGINE...");
        gtk_label_set_xalign(cast(GtkLabel*)siriStateLbl, 0.0f);
        addCssClass(siriStateLbl, "siri-state-lbl");

        siriTranscriptLbl = gtk_label_new("Heard: —   •   B.O.B.: Say \"Hey Bob\" or tap PUSH TO TALK.");
        gtk_label_set_xalign(cast(GtkLabel*)siriTranscriptLbl, 0.0f);
        gtk_label_set_line_wrap(cast(GtkLabel*)siriTranscriptLbl, 1);
        addCssClass(siriTranscriptLbl, "siri-transcript-lbl");

        gtk_box_pack_start(cast(GtkBox*)siriTextVBox, siriStateLbl, 0, 1, 0);
        gtk_box_pack_start(cast(GtkBox*)siriTextVBox, siriTranscriptLbl, 0, 1, 0);
        gtk_box_pack_start(cast(GtkBox*)siriStripBox, siriTextVBox, 1, 1, 2);

        osMicFixBtn = gtk_button_new_with_label("OS MIC MUTED — TAP TO FIX");
        gtk_widget_set_size_request(osMicFixBtn, 218, 48);
        addCssClass(osMicFixBtn, "btn-amber");
        connectSignal(osMicFixBtn, "clicked", cast(GCallback)&onOsMicFixClicked, cast(gpointer)this);
        gtk_box_pack_end(cast(GtkBox*)siriStripBox, osMicFixBtn, 0, 0, 0);

        siriCancelBtn = gtk_button_new_with_label("CANCEL");
        gtk_widget_set_size_request(siriCancelBtn, 116, 48);
        addCssClass(siriCancelBtn, "btn-amber");
        connectSignal(siriCancelBtn, "clicked", cast(GCallback)&onCancelStagedClicked, cast(gpointer)this);
        gtk_box_pack_end(cast(GtkBox*)siriStripBox, siriCancelBtn, 0, 0, 0);

        siriGoBtn = gtk_button_new_with_label("GO");
        gtk_widget_set_size_request(siriGoBtn, 116, 48);
        addCssClass(siriGoBtn, "btn-go");
        connectSignal(siriGoBtn, "clicked", cast(GCallback)&onConfirmGoClicked, cast(gpointer)this);
        gtk_box_pack_end(cast(GtkBox*)siriStripBox, siriGoBtn, 0, 0, 0);

        // ====================================================================
        // 2. Touch Workspace Switcher Bar
        // ====================================================================
        auto navBox = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 10);
        addCssClass(navBox, "nav-bar");
        gtk_box_pack_start(cast(GtkBox*)rootVBox, navBox, 0, 1, 0);

        tabDeckBtn = gtk_button_new_with_label("1. COMMAND DECK");
        tabConsoleBtn = gtk_button_new_with_label("2. CONSOLE & PROOF FEED");
        tabStationsBtn = gtk_button_new_with_label("3. STATIONS & AUDIO");
        addCssClass(tabDeckBtn, "tab-active");
        connectSignal(tabDeckBtn, "clicked", cast(GCallback)&onSwitchTabDeck, cast(gpointer)this);
        connectSignal(tabConsoleBtn, "clicked", cast(GCallback)&onSwitchTabConsole, cast(gpointer)this);
        connectSignal(tabStationsBtn, "clicked", cast(GCallback)&onSwitchTabStations, cast(gpointer)this);

        gtk_box_pack_start(cast(GtkBox*)navBox, tabDeckBtn, 1, 1, 0);
        gtk_box_pack_start(cast(GtkBox*)navBox, tabConsoleBtn, 1, 1, 0);
        gtk_box_pack_start(cast(GtkBox*)navBox, tabStationsBtn, 1, 1, 0);

        // ====================================================================
        // 3. Main 3-View GtkStack
        // ====================================================================
        mainStack = gtk_stack_new();
        gtk_stack_set_transition_type(cast(GtkStack*)mainStack, GTK_STACK_TRANSITION_CROSSFADE);
        gtk_widget_set_vexpand(mainStack, 1);
        gtk_box_pack_start(cast(GtkBox*)rootVBox, mainStack, 1, 1, 0);

        buildDeckView();
        buildConsoleView();
        buildStationsAudioView();

        // Footer Telemetry Strip
        auto footerBox = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 10);
        gtk_container_set_border_width(cast(GtkContainer*)footerBox, 6);
        footerStatusLbl = gtk_label_new("B.O.B. v0.7.4 | Goldmont SSE4.2 | Siri PipeWire Voice + GTK3 Deck");
        gtk_label_set_xalign(cast(GtkLabel*)footerStatusLbl, 0.0f);
        addCssClass(footerStatusLbl, "muted-lbl");
        gtk_box_pack_start(cast(GtkBox*)footerBox, footerStatusLbl, 1, 1, 6);
        gtk_box_pack_end(cast(GtkBox*)rootVBox, footerBox, 0, 1, 0);

        if (enableTray && g_appIndicatorLoaded) {
            setupAppIndicator();
        }

        gtk_widget_show_all(window);
        gtk_widget_hide(osMicFixBtn);
        gtk_widget_hide(siriGoBtn);
        gtk_widget_hide(siriCancelBtn);
        if (startMinimized) {
            gtk_widget_hide(window);
        }

        // Seed initial state & arm adaptive battery-smart timer
        refreshAll(true);
        rearmAdaptivePollTimer();
    }

    private void buildDeckView() {
        auto deckVBox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 10);
        gtk_container_set_border_width(cast(GtkContainer*)deckVBox, 12);

        // Filter & Portal Bar
        auto topBar = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
        static immutable string[5] kMods = ["ALL", "HOST", "MOTION", "IO", "RULES"];
        for (size_t i = 0; i < 5; ++i) {
            auto mb = gtk_button_new_with_label(kMods[i].toStringz());
            addCssClass(mb, "mod-pill");
            if (i == 0) addCssClass(mb, "mod-active");
            modButtons[i] = mb;
            gtk_box_pack_start(cast(GtkBox*)topBar, mb, 0, 0, 0);
        }
        connectSignal(modButtons[0], "clicked", cast(GCallback)&onModAll, cast(gpointer)this);
        connectSignal(modButtons[1], "clicked", cast(GCallback)&onModHost, cast(gpointer)this);
        connectSignal(modButtons[2], "clicked", cast(GCallback)&onModMotion, cast(gpointer)this);
        connectSignal(modButtons[3], "clicked", cast(GCallback)&onModIo, cast(gpointer)this);
        connectSignal(modButtons[4], "clicked", cast(GCallback)&onModRules, cast(gpointer)this);

        auto prevBtn = gtk_button_new_with_label("◀ PREV");
        auto nextBtn = gtk_button_new_with_label("NEXT ▶");
        deckPageLbl = gtk_label_new("Page 1 / 1");
        addCssClass(deckPageLbl, "muted-lbl");
        connectSignal(prevBtn, "clicked", cast(GCallback)&onDeckPrevPage, cast(gpointer)this);
        connectSignal(nextBtn, "clicked", cast(GCallback)&onDeckNextPage, cast(gpointer)this);
        gtk_box_pack_start(cast(GtkBox*)topBar, prevBtn, 0, 0, 4);
        gtk_box_pack_start(cast(GtkBox*)topBar, deckPageLbl, 0, 0, 4);
        gtk_box_pack_start(cast(GtkBox*)topBar, nextBtn, 0, 0, 0);

        portalBtn = gtk_button_new_with_label("OPEN :12000 STUDIO PORTAL ↗");
        addCssClass(portalBtn, "btn-cyan");
        connectSignal(portalBtn, "clicked", cast(GCallback)&onOpenStudioPortal, cast(gpointer)this);
        gtk_box_pack_end(cast(GtkBox*)topBar, portalBtn, 0, 0, 0);

        gtk_box_pack_start(cast(GtkBox*)deckVBox, topBar, 0, 1, 0);

        // 3x3 Touch Tile Grid ([1]..[9])
        auto grid = gtk_grid_new();
        gtk_grid_set_row_spacing(cast(GtkGrid*)grid, 10);
        gtk_grid_set_column_spacing(cast(GtkGrid*)grid, 10);
        gtk_grid_set_row_homogeneous(cast(GtkGrid*)grid, 1);
        gtk_grid_set_column_homogeneous(cast(GtkGrid*)grid, 1);
        gtk_widget_set_hexpand(grid, 1);
        gtk_widget_set_vexpand(grid, 1);

        GCallback[9] kTileHandlers = [
            cast(GCallback)&onTile0, cast(GCallback)&onTile1, cast(GCallback)&onTile2,
            cast(GCallback)&onTile3, cast(GCallback)&onTile4, cast(GCallback)&onTile5,
            cast(GCallback)&onTile6, cast(GCallback)&onTile7, cast(GCallback)&onTile8
        ];

        for (int idx = 0; idx < 9; ++idx) {
            tileSlotNums[idx] = idx + 1;
            auto btn = gtk_button_new_with_label("");
            addCssClass(btn, "deck-tile");
            addCssClass(btn, "deck-tile-empty");

            // Replace inner label with clean 2-line VBox inside the button
            gtk_container_foreach(cast(GtkContainer*)btn, &destroyChildCallback, null);
            auto inner = gtk_box_new(GTK_ORIENTATION_VERTICAL, 6);
            auto tLbl  = gtk_label_new(format("[%d] Empty Slot", idx + 1).toStringz());
            gtk_label_set_xalign(cast(GtkLabel*)tLbl, 0.0f);
            gtk_label_set_line_wrap(cast(GtkLabel*)tLbl, 1);
            addCssClass(tLbl, "title-lbl");

            auto mLbl  = gtk_label_new("Pair or sync a Mech-Studio station");
            gtk_label_set_xalign(cast(GtkLabel*)mLbl, 0.0f);
            gtk_label_set_line_wrap(cast(GtkLabel*)mLbl, 1);
            addCssClass(mLbl, "muted-lbl");

            gtk_box_pack_start(cast(GtkBox*)inner, tLbl, 0, 1, 0);
            gtk_box_pack_start(cast(GtkBox*)inner, mLbl, 0, 1, 0);
            gtk_container_add(cast(GtkContainer*)btn, inner);

            connectSignal(btn, "clicked", kTileHandlers[idx], cast(gpointer)this);

            tileButtons[idx]   = btn;
            tileTitleLbls[idx] = tLbl;
            tileMetaLbls[idx]  = mLbl;

            gtk_grid_attach(cast(GtkGrid*)grid, btn, idx % 3, idx / 3, 1, 1);
        }

        gtk_box_pack_start(cast(GtkBox*)deckVBox, grid, 1, 1, 0);
        gtk_stack_add_named(cast(GtkStack*)mainStack, deckVBox, "deck");
    }

    private void buildConsoleView() {
        auto conVBox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 10);
        gtk_container_set_border_width(cast(GtkContainer*)conVBox, 12);

        // Prominent Say-Go / Slot Action Row in Console & Proof Feed
        consoleActionRow = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 10);
        consoleConfirmBtn = gtk_button_new_with_label("CONFIRM (GO)");
        addCssClass(consoleConfirmBtn, "btn-go");
        gtk_widget_set_sensitive(consoleConfirmBtn, 0);
        connectSignal(consoleConfirmBtn, "clicked", cast(GCallback)&onConfirmGoClicked, cast(gpointer)this);

        consoleAbortBtn = gtk_button_new_with_label("ABORT / CANCEL");
        addCssClass(consoleAbortBtn, "btn-amber");
        gtk_widget_set_sensitive(consoleAbortBtn, 0);
        connectSignal(consoleAbortBtn, "clicked", cast(GCallback)&onCancelStagedClicked, cast(gpointer)this);

        auto quickSitrepBtn = gtk_button_new_with_label("FULL SITREP");
        connectSignal(quickSitrepBtn, "clicked", cast(GCallback)&onQuickSitrepClicked, cast(gpointer)this);

        auto quickHaltBtn = gtk_button_new_with_label("IMMEDIATE HALT");
        addCssClass(quickHaltBtn, "btn-danger");
        connectSignal(quickHaltBtn, "clicked", cast(GCallback)&onQuickHaltClicked, cast(gpointer)this);

        gtk_box_pack_start(cast(GtkBox*)consoleActionRow, consoleConfirmBtn, 1, 1, 0);
        gtk_box_pack_start(cast(GtkBox*)consoleActionRow, consoleAbortBtn, 1, 1, 0);
        gtk_box_pack_start(cast(GtkBox*)consoleActionRow, quickSitrepBtn, 0, 0, 0);
        gtk_box_pack_start(cast(GtkBox*)consoleActionRow, quickHaltBtn, 0, 0, 0);
        gtk_box_pack_start(cast(GtkBox*)conVBox, consoleActionRow, 0, 1, 0);

        // Scrollable Utterance / Proof Feed
        auto sw = gtk_scrolled_window_new(null, null);
        gtk_scrolled_window_set_policy(cast(GtkScrolledWindow*)sw, GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC);
        gtk_widget_set_vexpand(sw, 1);

        feedListBox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 8);
        gtk_container_set_border_width(cast(GtkContainer*)feedListBox, 4);
        gtk_container_add(cast(GtkContainer*)sw, feedListBox);
        gtk_box_pack_start(cast(GtkBox*)conVBox, sw, 1, 1, 0);

        // Bottom Command Entry Bar
        auto composer = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
        cmdEntry = gtk_entry_new();
        gtk_entry_set_placeholder_text(
            cast(GtkEntry*)cmdEntry,
            "Ask B.O.B. math, diagnostics, standing rules, or station commands (e.g. 'shave a sixteenth off of 24 inches')..."
        );
        gtk_widget_set_hexpand(cmdEntry, 1);
        connectSignal(cmdEntry, "activate", cast(GCallback)&onSendCommandClicked, cast(gpointer)this);

        auto sendBtn = gtk_button_new_with_label("SEND");
        gtk_widget_set_size_request(sendBtn, 128, 48);
        addCssClass(sendBtn, "btn-cyan");
        connectSignal(sendBtn, "clicked", cast(GCallback)&onSendCommandClicked, cast(gpointer)this);

        gtk_box_pack_start(cast(GtkBox*)composer, cmdEntry, 1, 1, 0);
        gtk_box_pack_end(cast(GtkBox*)composer, sendBtn, 0, 0, 0);
        gtk_box_pack_end(cast(GtkBox*)conVBox, composer, 0, 1, 0);

        gtk_stack_add_named(cast(GtkStack*)mainStack, conVBox, "console");
    }

    private void buildStationsAudioView() {
        auto stVBox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 10);
        gtk_container_set_border_width(cast(GtkContainer*)stVBox, 12);

        // 1. Inline Pair New Station Bar
        auto pairCard = gtk_box_new(GTK_ORIENTATION_VERTICAL, 8);
        addCssClass(pairCard, "card-box");
        auto pairHdr = gtk_label_new("PAIR NEW MECH-STUDIO STATION (HMAC-SHA256 6-DIGIT PIN)");
        gtk_label_set_xalign(cast(GtkLabel*)pairHdr, 0.0f);
        addCssClass(pairHdr, "title-lbl");
        gtk_box_pack_start(cast(GtkBox*)pairCard, pairHdr, 0, 1, 0);

        auto pairRow = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
        pairAliasEntry = gtk_entry_new();
        gtk_entry_set_placeholder_text(cast(GtkEntry*)pairAliasEntry, "Station Alias (e.g. saw-cell)");
        pairHostEntry = gtk_entry_new();
        gtk_entry_set_placeholder_text(cast(GtkEntry*)pairHostEntry, "Host:Port (e.g. 192.0.2.40:12000)");
        gtk_widget_set_hexpand(pairHostEntry, 1);
        pairPinEntry = gtk_entry_new();
        gtk_entry_set_placeholder_text(cast(GtkEntry*)pairPinEntry, "6-Digit PIN");

        auto pairBtn = gtk_button_new_with_label("PAIR STATION");
        addCssClass(pairBtn, "btn-cyan");
        connectSignal(pairBtn, "clicked", cast(GCallback)&onPairStationClicked, cast(gpointer)this);

        auto syncAllBtn = gtk_button_new_with_label("SYNC ALL");
        connectSignal(syncAllBtn, "clicked", cast(GCallback)&onSyncAllStationsClicked, cast(gpointer)this);

        gtk_box_pack_start(cast(GtkBox*)pairRow, pairAliasEntry, 0, 1, 0);
        gtk_box_pack_start(cast(GtkBox*)pairRow, pairHostEntry, 1, 1, 0);
        gtk_box_pack_start(cast(GtkBox*)pairRow, pairPinEntry, 0, 1, 0);
        gtk_box_pack_start(cast(GtkBox*)pairRow, pairBtn, 0, 0, 0);
        gtk_box_pack_start(cast(GtkBox*)pairRow, syncAllBtn, 0, 0, 0);
        gtk_box_pack_start(cast(GtkBox*)pairCard, pairRow, 0, 1, 0);

        pairFeedbackLbl = gtk_label_new("Ready to pair with Mech-Studio v1.8+ stations.");
        gtk_label_set_xalign(cast(GtkLabel*)pairFeedbackLbl, 0.0f);
        addCssClass(pairFeedbackLbl, "muted-lbl");
        gtk_box_pack_start(cast(GtkBox*)pairCard, pairFeedbackLbl, 0, 1, 0);
        gtk_box_pack_start(cast(GtkBox*)stVBox, pairCard, 0, 1, 0);

        // 2. Paired Stations Scrollable Table
        auto sw = gtk_scrolled_window_new(null, null);
        gtk_scrolled_window_set_policy(cast(GtkScrolledWindow*)sw, GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC);
        gtk_widget_set_vexpand(sw, 1);

        stationsListBox = gtk_box_new(GTK_ORIENTATION_VERTICAL, 8);
        gtk_container_add(cast(GtkContainer*)sw, stationsListBox);
        gtk_box_pack_start(cast(GtkBox*)stVBox, sw, 1, 1, 0);

        // 3. Microphone & Piper Neural TTS Segmented Touch Pill Bar (Zero White Popups)
        auto audioCard = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 8);
        addCssClass(audioCard, "card-box");

        auto micLbl = gtk_label_new("MIC INPUT:");
        addCssClass(micLbl, "muted-lbl");
        gtk_box_pack_start(cast(GtkBox*)audioCard, micLbl, 0, 0, 2);

        static immutable string[3] kMicLabels = ["AUTO", "INTERNAL", "BLUETOOTH"];
        for (size_t i = 0; i < 3; ++i) {
            auto pb = gtk_button_new_with_label(kMicLabels[i].toStringz());
            addCssClass(pb, "mod-pill");
            if (i == 0) addCssClass(pb, "mod-active");
            micPillBtns[i] = pb;
            gtk_box_pack_start(cast(GtkBox*)audioCard, pb, 0, 0, 0);
        }
        connectSignal(micPillBtns[0], "clicked", cast(GCallback)&onTrayMicAuto, cast(gpointer)this);
        connectSignal(micPillBtns[1], "clicked", cast(GCallback)&onTrayMicInternal, cast(gpointer)this);
        connectSignal(micPillBtns[2], "clicked", cast(GCallback)&onTrayMicBluetooth, cast(gpointer)this);

        audioMicMuteBtn = gtk_button_new_with_label("MIC: LIVE");
        connectSignal(audioMicMuteBtn, "clicked", cast(GCallback)&onMicMuteClicked, cast(gpointer)this);
        gtk_box_pack_start(cast(GtkBox*)audioCard, audioMicMuteBtn, 0, 0, 2);

        auto voiceLbl = gtk_label_new("PIPER VOICE:");
        addCssClass(voiceLbl, "muted-lbl");
        gtk_box_pack_start(cast(GtkBox*)audioCard, voiceLbl, 0, 0, 4);

        static immutable string[2] kVoiceLabels = ["ALAN", "RYAN"];
        for (size_t i = 0; i < 2; ++i) {
            auto vb = gtk_button_new_with_label(kVoiceLabels[i].toStringz());
            addCssClass(vb, "mod-pill");
            if (i == 0) addCssClass(vb, "mod-active");
            voicePillBtns[i] = vb;
            gtk_box_pack_start(cast(GtkBox*)audioCard, vb, 0, 0, 0);
        }
        connectSignal(voicePillBtns[0], "clicked", cast(GCallback)&onVoicePillAlan, cast(gpointer)this);
        connectSignal(voicePillBtns[1], "clicked", cast(GCallback)&onVoicePillRyan, cast(gpointer)this);

        ttsMuteBtn = gtk_button_new_with_label("SPEAKER TTS: ON");
        connectSignal(ttsMuteBtn, "clicked", cast(GCallback)&onTtsMuteClicked, cast(gpointer)this);
        gtk_box_pack_end(cast(GtkBox*)audioCard, ttsMuteBtn, 0, 0, 0);

        gtk_box_pack_end(cast(GtkBox*)stVBox, audioCard, 0, 1, 0);
        gtk_stack_add_named(cast(GtkStack*)mainStack, stVBox, "stations");
    }

    private void setupAppIndicator() {
        indicator = app_indicator_new("mech-bob-applet", "mech-bob", APP_INDICATOR_CATEGORY_APPLICATION_STATUS);
        if (indicator is null) return;

        string iconDir = resolveIconThemeDir();
        if (iconDir.length > 0) {
            app_indicator_set_icon_theme_path(indicator, iconDir.toStringz());
        }
        app_indicator_set_title(indicator, "Mech-Bob Magistrate");
        app_indicator_set_status(indicator, APP_INDICATOR_STATUS_ACTIVE);

        trayMenu        = gtk_menu_new();
        trayOpenItem    = gtk_menu_item_new_with_label("Open / Hide B.O.B. Deck");
        trayMicMuteItem = gtk_menu_item_new_with_label("Microphone: Mute");
        auto micAutoIt  = gtk_menu_item_new_with_label("Mic Input: Auto");
        auto micIntIt   = gtk_menu_item_new_with_label("Mic Input: Internal");
        auto micBtIt    = gtk_menu_item_new_with_label("Mic Input: Bluetooth");
        auto syncIt     = gtk_menu_item_new_with_label("Sync Paired Stations");
        trayOrder66Item = gtk_menu_item_new_with_label("Execute Order 66 Lockdown");
        auto quitIt     = gtk_menu_item_new_with_label("Quit GUI (Keep bobd Running)");

        connectSignal(trayOpenItem,    "activate", cast(GCallback)&onTrayToggleWindow, cast(gpointer)this);
        connectSignal(trayMicMuteItem, "activate", cast(GCallback)&onMicMuteClicked, cast(gpointer)this);
        connectSignal(micAutoIt,       "activate", cast(GCallback)&onTrayMicAuto, cast(gpointer)this);
        connectSignal(micIntIt,        "activate", cast(GCallback)&onTrayMicInternal, cast(gpointer)this);
        connectSignal(micBtIt,         "activate", cast(GCallback)&onTrayMicBluetooth, cast(gpointer)this);
        connectSignal(syncIt,          "activate", cast(GCallback)&onSyncAllStationsClicked, cast(gpointer)this);
        connectSignal(trayOrder66Item, "activate", cast(GCallback)&onTrayOrder66Immediate, cast(gpointer)this);
        connectSignal(quitIt,          "activate", cast(GCallback)&onTrayQuitGui, cast(gpointer)this);

        gtk_menu_shell_append(cast(GtkMenuShell*)trayMenu, trayOpenItem);
        gtk_menu_shell_append(cast(GtkMenuShell*)trayMenu, gtk_separator_menu_item_new());
        gtk_menu_shell_append(cast(GtkMenuShell*)trayMenu, trayMicMuteItem);
        gtk_menu_shell_append(cast(GtkMenuShell*)trayMenu, micAutoIt);
        gtk_menu_shell_append(cast(GtkMenuShell*)trayMenu, micIntIt);
        gtk_menu_shell_append(cast(GtkMenuShell*)trayMenu, micBtIt);
        gtk_menu_shell_append(cast(GtkMenuShell*)trayMenu, gtk_separator_menu_item_new());
        gtk_menu_shell_append(cast(GtkMenuShell*)trayMenu, syncIt);
        gtk_menu_shell_append(cast(GtkMenuShell*)trayMenu, trayOrder66Item);
        gtk_menu_shell_append(cast(GtkMenuShell*)trayMenu, gtk_separator_menu_item_new());
        gtk_menu_shell_append(cast(GtkMenuShell*)trayMenu, quitIt);

        gtk_widget_show_all(trayMenu);
        app_indicator_set_menu(indicator, cast(GtkMenu*)trayMenu);
    }

    void rearmAdaptivePollTimer() {
        bool vis = (window !is null && gtk_widget_get_visible(window) != 0);
        bool activeVoiceOrSayGo = status.daemonOnline && (
            status.voiceState == "AWAKE_LISTENING" ||
            status.voiceState == "PTT_LISTENING" ||
            status.voiceState == "THINKING" ||
            status.voiceState == "SPEAKING" ||
            status.ttsPlaying ||
            status.dialogState == "EXPECT_CONFIRM" ||
            status.dialogState == "EXPECT_SLOT" ||
            status.dialogState == "EXPECT_STUDIO_COMMIT" ||
            (deck.valid && deck.armedSlot > 0)
        );
        // 2000 ms hidden; 120 ms during active voice/Say-Go; 500 ms when visible & idle
        uint wantMs = !vis ? 2000u : (activeVoiceOrSayGo ? 120u : 500u);
        if (pollTimerId != 0 && currentPollIntervalMs == wantMs) return;
        if (pollTimerId != 0) {
            g_source_remove(pollTimerId);
            pollTimerId = 0;
        }
        currentPollIntervalMs = wantMs;
        pollTimerId = g_timeout_add(wantMs, &onPeriodicTick, cast(gpointer)this);
    }

    void switchWorkspaceTab(string name) {
        gtk_stack_set_visible_child_name(cast(GtkStack*)mainStack, name.toStringz());
        removeCssClass(tabDeckBtn, "tab-active");
        removeCssClass(tabConsoleBtn, "tab-active");
        removeCssClass(tabStationsBtn, "tab-active");
        if (name == "deck") addCssClass(tabDeckBtn, "tab-active");
        else if (name == "console") addCssClass(tabConsoleBtn, "tab-active");
        else if (name == "stations") addCssClass(tabStationsBtn, "tab-active");
    }

    void appendFeedCard(GuiFeedCard c) {
        if (feedCards.length >= 24) {
            feedCards = feedCards[1 .. $];
        }
        feedCards ~= c;
        rebuildFeedWidgets();
    }

    private void rebuildFeedWidgets() {
        if (feedListBox is null) return;
        gtk_container_foreach(cast(GtkContainer*)feedListBox, &destroyChildCallback, null);

        if (feedCards.length == 0) {
            auto emptyCard = gtk_box_new(GTK_ORIENTATION_VERTICAL, 4);
            addCssClass(emptyCard, "card-box");
            auto lbl = gtk_label_new("Console & Proof Feed ready. Utterances, exact ShopRational math, and ROBDD safety proofs appear here.");
            gtk_label_set_xalign(cast(GtkLabel*)lbl, 0.0f);
            gtk_label_set_line_wrap(cast(GtkLabel*)lbl, 1);
            addCssClass(lbl, "muted-lbl");
            gtk_box_pack_start(cast(GtkBox*)emptyCard, lbl, 0, 1, 0);
            gtk_box_pack_start(cast(GtkBox*)feedListBox, emptyCard, 0, 1, 0);
            gtk_widget_show_all(feedListBox);
            return;
        }

        // Newest card at the top for instant eyes-on feedback
        for (ptrdiff_t i = cast(ptrdiff_t)feedCards.length - 1; i >= 0; --i) {
            const auto c = &feedCards[cast(size_t)i];
            auto card = gtk_box_new(GTK_ORIENTATION_VERTICAL, 4);
            if (!c.ok) addCssClass(card, "card-error");
            else if (c.proactive) addCssClass(card, "card-proactive");
            else addCssClass(card, "card-box");

            string qHdr = c.query.length > 0
                ? format("▶ %s   [%s | %.2f ms]", c.query, c.dialogState, cast(double)c.elapsedUs / 1000.0)
                : format("▶ B.O.B. [%s]", c.dialogState);
            auto qLbl = gtk_label_new(qHdr.toStringz());
            gtk_label_set_xalign(cast(GtkLabel*)qLbl, 0.0f);
            gtk_label_set_line_wrap(cast(GtkLabel*)qLbl, 1);
            addCssClass(qLbl, "muted-lbl");

            auto rLbl = gtk_label_new(c.reply.toStringz());
            gtk_label_set_xalign(cast(GtkLabel*)rLbl, 0.0f);
            gtk_label_set_line_wrap(cast(GtkLabel*)rLbl, 1);
            gtk_label_set_selectable(cast(GtkLabel*)rLbl, 1);

            gtk_box_pack_start(cast(GtkBox*)card, qLbl, 0, 1, 0);
            gtk_box_pack_start(cast(GtkBox*)card, rLbl, 0, 1, 0);

            if (c.spoken.length > 0 && c.spoken != c.reply) {
                auto sLbl = gtk_label_new(("Spoken: \"" ~ c.spoken ~ "\"").toStringz());
                gtk_label_set_xalign(cast(GtkLabel*)sLbl, 0.0f);
                gtk_label_set_line_wrap(cast(GtkLabel*)sLbl, 1);
                addCssClass(sLbl, "muted-lbl");
                gtk_box_pack_start(cast(GtkBox*)card, sLbl, 0, 1, 0);
            }
            if (c.proofBadge.length > 0) {
                auto pLbl = gtk_label_new(("PROOF: " ~ c.proofBadge).toStringz());
                gtk_label_set_xalign(cast(GtkLabel*)pLbl, 0.0f);
                gtk_label_set_line_wrap(cast(GtkLabel*)pLbl, 1);
                addCssClass(pLbl, "proof-lbl");
                gtk_box_pack_start(cast(GtkBox*)card, pLbl, 0, 1, 0);
            }

            gtk_box_pack_start(cast(GtkBox*)feedListBox, card, 0, 1, 0);
        }
        gtk_widget_show_all(feedListBox);
    }

    private void rebuildStationsWidgets() {
        if (stationsListBox is null) return;
        gtk_container_foreach(cast(GtkContainer*)stationsListBox, &destroyChildCallback, null);
        stationBtnCtxRoots.length = 0;

        // Update header station combo cleanly without recursive signal triggers
        suppressSignals = true;
        gtk_combo_box_text_remove_all(cast(GtkComboBoxText*)stationCombo);
        gtk_combo_box_text_append(cast(GtkComboBoxText*)stationCombo, "local", "Station: local (127.0.0.1)");
        foreach (ref s; stations) {
            string badge = s.reachable ? "● ONLINE" : "○ OFFLINE";
            string lbl = format("Station: %s [%s]", s.aliasName, badge);
            gtk_combo_box_text_append(cast(GtkComboBoxText*)stationCombo, s.aliasName.toStringz(), lbl.toStringz());
        }
        string wantActive = deck.activeStationAlias.length > 0 ? deck.activeStationAlias
                          : (status.activeStation.length > 0 ? status.activeStation : "local");
        if (gtk_combo_box_set_active_id(cast(GtkComboBox*)stationCombo, wantActive.toStringz()) == 0) {
            gtk_combo_box_set_active_id(cast(GtkComboBox*)stationCombo, "local");
        }
        suppressSignals = false;

        if (stations.length == 0) {
            auto emptyRow = gtk_box_new(GTK_ORIENTATION_VERTICAL, 4);
            addCssClass(emptyRow, "card-box");
            auto lbl = gtk_label_new("No remote Mech-Studio stations paired yet. Enter Alias, Host:Port, and 6-digit PIN above.");
            gtk_label_set_xalign(cast(GtkLabel*)lbl, 0.0f);
            addCssClass(lbl, "muted-lbl");
            gtk_box_pack_start(cast(GtkBox*)emptyRow, lbl, 0, 1, 0);
            gtk_box_pack_start(cast(GtkBox*)stationsListBox, emptyRow, 0, 1, 0);
            gtk_widget_show_all(stationsListBox);
            return;
        }

        foreach (size_t idx, ref st; stations) {
            auto row = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 10);
            addCssClass(row, "card-box");

            auto dot = gtk_label_new(st.reachable ? "ONLINE" : "OFFLINE");
            addCssClass(dot, st.reachable ? "pill-online" : "pill-offline");

            string desc = format("%s  (%s)  —  %d blocks, %d tags%s",
                                 st.aliasName, st.endpointUrl, st.blocksCount, st.tagsCount,
                                 st.isDefault ? "  [FOCUSED]" : "");
            auto dLbl = gtk_label_new(desc.toStringz());
            gtk_label_set_xalign(cast(GtkLabel*)dLbl, 0.0f);
            gtk_widget_set_hexpand(dLbl, 1);

            auto ctx = new StationButtonCtx(this, st.aliasName, st.endpointUrl);
            stationBtnCtxRoots ~= ctx;

            auto attachBtn = gtk_button_new_with_label("ATTACH");
            addCssClass(attachBtn, "btn-cyan");
            connectSignal(attachBtn, "clicked", cast(GCallback)&onStationRowAttach, cast(gpointer)ctx);

            auto syncBtn = gtk_button_new_with_label("SYNC MANIFEST");
            connectSignal(syncBtn, "clicked", cast(GCallback)&onStationRowSync, cast(gpointer)ctx);

            auto portalStBtn = gtk_button_new_with_label("PORTAL :12000");
            connectSignal(portalStBtn, "clicked", cast(GCallback)&onStationRowPortal, cast(gpointer)ctx);

            auto unpairBtn = gtk_button_new_with_label("UNPAIR");
            addCssClass(unpairBtn, "btn-danger");
            connectSignal(unpairBtn, "clicked", cast(GCallback)&onStationRowUnpair, cast(gpointer)ctx);

            gtk_box_pack_start(cast(GtkBox*)row, dot, 0, 0, 0);
            gtk_box_pack_start(cast(GtkBox*)row, dLbl, 1, 1, 4);
            gtk_box_pack_start(cast(GtkBox*)row, attachBtn, 0, 0, 0);
            gtk_box_pack_start(cast(GtkBox*)row, syncBtn, 0, 0, 0);
            gtk_box_pack_start(cast(GtkBox*)row, portalStBtn, 0, 0, 0);
            gtk_box_pack_start(cast(GtkBox*)row, unpairBtn, 0, 0, 0);

            gtk_box_pack_start(cast(GtkBox*)stationsListBox, row, 0, 1, 0);
        }
        gtk_widget_show_all(stationsListBox);
    }

    private void renderDeckTiles() {
        int curPg = deck.valid ? (deck.pageIndex + 1) : 1;
        int totPg = (deck.valid && deck.totalPages > 0) ? deck.totalPages : 1;
        gtk_label_set_text(cast(GtkLabel*)deckPageLbl, format("Page %d / %d (%d items)", curPg, totPg, deck.totalItems).toStringz());

        static immutable string[5] kMods = ["ALL", "HOST", "MOTION", "IO", "RULES"];
        string actMod = deck.valid && deck.activeModule.length > 0 ? deck.activeModule : selectedModule;
        for (size_t i = 0; i < 5; ++i) {
            removeCssClass(modButtons[i], "mod-active");
            if (kMods[i] == actMod) addCssClass(modButtons[i], "mod-active");
        }

        for (int idx = 0; idx < 9; ++idx) {
            auto btn = tileButtons[idx];
            removeCssClass(btn, "deck-tile-host");
            removeCssClass(btn, "deck-tile-act");
            removeCssClass(btn, "deck-tile-armed");
            removeCssClass(btn, "deck-tile-empty");

            if (deck.valid && idx < cast(int)deck.slots.length) {
                const auto sl = &deck.slots[idx];
                tileSlotNums[idx] = sl.slot;
                bool isArmed = sl.armed || (deck.armedSlot > 0 && deck.armedSlot == sl.slot);
                bool isAct   = (sl.executionClass == "MACHINE_ACTUATION");

                if (isArmed) addCssClass(btn, "deck-tile-armed");
                else if (isAct) addCssClass(btn, "deck-tile-act");
                else addCssClass(btn, "deck-tile-host");

                string topLine = isArmed
                    ? format("[%d] %s  •  TAP TO CONFIRM (GO)", sl.slot, sl.name)
                    : format("[%d] %s", sl.slot, sl.name);
                string subLine = format("%s (L%d)%s%s",
                    isAct ? "MACHINE_ACTUATION" : "HOST_ACTION",
                    sl.minTier,
                    sl.stationAlias.length > 0 ? (" @ " ~ sl.stationAlias) : "",
                    sl.paramSummary.length > 0 ? (" — " ~ sl.paramSummary) : "");

                gtk_label_set_text(cast(GtkLabel*)tileTitleLbls[idx], topLine.toStringz());
                gtk_label_set_text(cast(GtkLabel*)tileMetaLbls[idx], subLine.toStringz());
                gtk_widget_set_sensitive(btn, 1);
            } else {
                tileSlotNums[idx] = idx + 1;
                addCssClass(btn, "deck-tile-empty");
                gtk_label_set_text(cast(GtkLabel*)tileTitleLbls[idx], format("[%d] —", idx + 1).toStringz());
                gtk_label_set_text(cast(GtkLabel*)tileMetaLbls[idx],
                    status.daemonOnline ? "No callable assigned to this slot" : "Waiting for bobd on 127.0.0.1:12002...");
                gtk_widget_set_sensitive(btn, 0);
            }
        }
    }

    void refreshAll(bool forceStations = false) {
        ulong nowMs = nowMonoMs();

        // 1. Drain single-instance IPC socket commands
        if (ipcServer !is null) {
            foreach (cmd; ipcServer.pollCommands()) {
                handleSingleInstanceCommand(cmd);
            }
        }

        // 2. Poll lightweight /api/status (drives 11 Hz Siri orb & mic dBFS bar)
        status = client.fetchStatus();
        siriPulsePhase += 0.34;
        if (siriPulsePhase > TWO_PI) siriPulsePhase -= TWO_PI;

        // Zero-logout auto-launch of user-session PipeWire voice daemon when offline
        if (status.daemonOnline && !status.voiceOnline) {
            client.ensureUserVoiceDaemonRunning(nowMs);
        }

        bool vis = (window !is null && gtk_widget_get_visible(window) != 0);
        bool isArmedOrSayGo = status.daemonOnline && (
            (deck.valid && deck.armedSlot > 0) ||
            status.dialogState == "EXPECT_CONFIRM" ||
            status.dialogState == "EXPECT_SLOT" ||
            status.dialogState == "EXPECT_STUDIO_COMMIT"
        );
        ulong deckPeriodMs = isArmedOrSayGo ? 250UL : 1000UL;

        if (status.daemonOnline && vis) {
            if (forceStations || lastDeckPollMs == 0 || (nowMs - lastDeckPollMs) >= deckPeriodMs) {
                lastDeckPollMs = nowMs;
                deck = client.fetchDeck();
                auto newEvs = client.pollEventsSince(eventSeq);
                foreach (ref ev; newEvs) appendFeedCard(ev);
                if (forceStations ||
                    deck.deckSeq != lastRenderedDeckSeq ||
                    deck.armedSlot != lastRenderedArmedSlot ||
                    status.daemonOnline != lastRenderedDaemonOnline) {
                    lastRenderedDeckSeq      = deck.deckSeq;
                    lastRenderedArmedSlot    = deck.armedSlot;
                    lastRenderedDaemonOnline = status.daemonOnline;
                    renderDeckTiles();
                }
            }

            if (forceStations || lastStationsPollMs == 0 || (nowMs - lastStationsPollMs) >= 4000UL) {
                lastStationsPollMs = nowMs;
                stations = client.fetchStations();
                rebuildStationsWidgets();
            }
        } else if (!status.daemonOnline && vis) {
            if (lastRenderedDaemonOnline || lastRenderedDeckSeq != 0) {
                deck = GuiDeckSnapshot.init;
                lastRenderedDeckSeq      = 0;
                lastRenderedArmedSlot    = 0;
                lastRenderedDaemonOnline = false;
                renderDeckTiles();
            }
        }

        updateHeaderAndTrayState(nowMs);
        rearmAdaptivePollTimer();
    }

    private void updateHeaderAndTrayState(ulong nowMs) {
        bool isLocked = status.order66Active || status.stationTier.startsWith("L0");
        bool isSayGo  = status.daemonOnline && (
            status.dialogState == "EXPECT_CONFIRM" ||
            status.dialogState == "EXPECT_SLOT" ||
            status.dialogState == "EXPECT_STUDIO_COMMIT" ||
            (deck.valid && deck.armedSlot > 0)
        );
        bool isAwakeListening = status.voiceOnline && !status.micMuted &&
            (status.voiceState == "AWAKE_LISTENING" || status.voiceState == "PTT_LISTENING");

        // Determine RingVisualMode + label
        string stateText = "OFFLINE";
        if (!status.daemonOnline) {
            ringMode  = RingVisualMode.OFFLINE;
            stateText = "DAEMON OFFLINE";
        } else if (isLocked) {
            ringMode  = RingVisualMode.ORDER66_LOCKED;
            stateText = status.order66Active ? "ORDER_66 LOCKED" : "L0 LOCKED";
        } else if (isSayGo) {
            ringMode  = RingVisualMode.SAY_GO_STAGED;
            stateText = "SAY-GO STAGED";
        } else if (status.ttsPlaying || status.voiceState == "SPEAKING") {
            ringMode  = RingVisualMode.SPEAKING;
            stateText = "SPEAKING";
        } else if (isAwakeListening || (!status.micMuted && (status.pttActive || status.asrGear > 0))) {
            ringMode  = RingVisualMode.LISTENING;
            stateText = (status.voiceState == "PTT_LISTENING") ? "PTT LIVE" : "AWAKE • SPEAK";
        } else {
            ringMode  = RingVisualMode.READY;
            stateText = status.voiceOnline ? "READY • HEY BOB" : "READY • L2";
        }
        gtk_label_set_text(cast(GtkLabel*)ringStateLbl, stateText.toStringz());
        if (ringMode != lastDrawnRingMode) {
            lastDrawnRingMode = ringMode;
            gtk_widget_queue_draw(ringCanvas);
        }

        // Reachability badge
        removeCssClass(stationReachLbl, "pill-online");
        removeCssClass(stationReachLbl, "pill-offline");
        if (!status.daemonOnline) {
            gtk_label_set_text(cast(GtkLabel*)stationReachLbl, "OFFLINE");
            addCssClass(stationReachLbl, "pill-offline");
        } else if (deck.valid && deck.activeStationAlias.length > 0) {
            gtk_label_set_text(cast(GtkLabel*)stationReachLbl, deck.reachable ? "ONLINE" : "OFFLINE");
            addCssClass(stationReachLbl, deck.reachable ? "pill-online" : "pill-offline");
        } else {
            gtk_label_set_text(cast(GtkLabel*)stationReachLbl, "LOCAL");
            addCssClass(stationReachLbl, "pill-online");
        }

        // Microphone controls
        string srcUp = status.micSource.toUpper();
        string sttUp = status.sttEngine.toUpper();
        string micDesc = !status.voiceOnline
            ? format("VOICE: STARTING [%s]", srcUp)
            : (status.micMuted ? format("MIC: MUTED [%s]", srcUp)
                               : format("MIC: %s [%s]", srcUp, sttUp));
        gtk_label_set_text(cast(GtkLabel*)micStatusLbl, micDesc.toStringz());

        removeCssClass(micMuteBtn, "btn-muted");
        if (status.micMuted) {
            gtk_button_set_label(cast(GtkButton*)micMuteBtn, "UNMUTE MIC");
            addCssClass(micMuteBtn, "btn-muted");
            gtk_button_set_label(cast(GtkButton*)audioMicMuteBtn, "MIC: MUTED (TAP TO UNMUTE)");
        } else {
            gtk_button_set_label(cast(GtkButton*)micMuteBtn, "MUTE MIC");
            gtk_button_set_label(cast(GtkButton*)audioMicMuteBtn, "MIC: LIVE (TAP TO MUTE)");
        }

        removeCssClass(pttBtn, "btn-ptt-live");
        if (status.voiceState == "PTT_LISTENING" || status.voiceState == "AWAKE_LISTENING" || status.pttActive) {
            double remS = cast(double)status.voiceAwakeRemMs / 1000.0;
            string pLbl = remS > 0.1 ? format("● SPEAK (%.0fs)", remS) : "● PTT LIVE";
            gtk_button_set_label(cast(GtkButton*)pttBtn, pLbl.toStringz());
            addCssClass(pttBtn, "btn-ptt-live");
        } else {
            gtk_button_set_label(cast(GtkButton*)pttBtn, "PUSH TO TALK");
        }

        // Sync segmented touch pills (MIC INPUT + PIPER VOICE)
        static immutable string[3] kMicIds = ["auto", "internal", "bluetooth"];
        for (size_t i = 0; i < 3; ++i) {
            removeCssClass(micPillBtns[i], "mod-active");
            if (status.micSource == kMicIds[i]) addCssClass(micPillBtns[i], "mod-active");
        }
        static immutable string[2] kVoiceIds = ["alan", "ryan"];
        for (size_t i = 0; i < 2; ++i) {
            removeCssClass(voicePillBtns[i], "mod-active");
            if (status.preferredVoice == kVoiceIds[i]) addCssClass(voicePillBtns[i], "mod-active");
        }
        gtk_button_set_label(cast(GtkButton*)ttsMuteBtn, status.ttsMuted ? "SPEAKER TTS: MUTED" : "SPEAKER TTS: ON");

        // Always-Visible Siri Voice & Transcript Strip state
        removeCssClass(siriStripBox, "siri-strip");
        removeCssClass(siriStripBox, "siri-strip-awake");
        removeCssClass(siriStripBox, "siri-strip-saygo");
        if (isSayGo) addCssClass(siriStripBox, "siri-strip-saygo");
        else if (isAwakeListening) addCssClass(siriStripBox, "siri-strip-awake");
        else addCssClass(siriStripBox, "siri-strip");

        string siriTop;
        if (!status.daemonOnline) {
            siriTop = "BOBD OFFLINE (127.0.0.1:12002) — WAITING FOR SERVICE...";
        } else if (isSayGo) {
            siriTop = status.pendingSummary.length > 0
                ? ("SAY-GO STAGED: " ~ status.pendingSummary ~ "  (Say \"Go\" or tap GO)")
                : "SAY-GO STAGED — Say \"Go\" / \"Cancel\" or tap GO / CANCEL";
        } else if (!status.voiceOnline) {
            siriTop = "VOICE ENGINE STARTING IN USER PIPEWIRE SESSION...";
        } else if (status.micMuted) {
            siriTop = "MIC MUTED — Tap UNMUTE MIC or PUSH TO TALK to speak";
        } else if (status.voiceState == "AWAKE_LISTENING") {
            siriTop = format("● AWAKE — SPEAK COMMAND NOW (%.1fs)   •   STT: %s   •   %.1f dBFS",
                             cast(double)status.voiceAwakeRemMs / 1000.0, sttUp, status.micRmsDbfs);
        } else if (status.voiceState == "PTT_LISTENING") {
            siriTop = format("● PTT LIVE — SPEAK COMMAND NOW (%.1fs)   •   Tap PUSH TO TALK when done   •   %.1f dBFS",
                             cast(double)status.voiceAwakeRemMs / 1000.0, status.micRmsDbfs);
        } else if (status.voiceState == "THINKING") {
            siriTop = format("EVALUATING UTTERANCE (%s)...", sttUp);
        } else if (status.voiceState == "SPEAKING" || status.ttsPlaying) {
            siriTop = "B.O.B. SPEAKING (MIC SELF-DEAFENED TO PREVENT ECHO)";
        } else {
            siriTop = format("LISTENING FOR \"HEY BOB\"   •   STT: %s   •   %s (%d%%, %.1f dBFS)",
                             sttUp, srcUp, status.osMicPercent, status.micRmsDbfs);
        }
        gtk_label_set_text(cast(GtkLabel*)siriStateLbl, siriTop.toStringz());

        string heardStr = status.lastHeard.length > 0 ? status.lastHeard
                        : (feedCards.length > 0 ? feedCards[$ - 1].query : "—");
        string bobStr   = status.lastBobSpoken.length > 0 ? status.lastBobSpoken
                        : (feedCards.length > 0 ? feedCards[$ - 1].reply : "Say \"Hey Bob\" followed by a command, or tap PUSH TO TALK.");
        if (heardStr.length > 64) heardStr = heardStr[0 .. 64] ~ "...";
        if (bobStr.length > 96)   bobStr   = bobStr[0 .. 96] ~ "...";
        string trLine = format("Heard: \"%s\"   •   B.O.B.: \"%s\"", heardStr, bobStr);
        gtk_label_set_text(cast(GtkLabel*)siriTranscriptLbl, trLine.toStringz());
        bool orbActivelyAnimating = isAwakeListening ||
            status.voiceState == "THINKING" ||
            status.voiceState == "SPEAKING" ||
            status.ttsPlaying;
        if (orbActivelyAnimating || fabs(status.micRmsDbfs - lastDrawnOrbDbfs) >= 2.0) {
            lastDrawnOrbDbfs = status.micRmsDbfs;
            gtk_widget_queue_draw(siriOrbCanvas);
        }

        // One-tap PipeWire OS Mic Mute / Low Volume Guard button
        bool needOsMicFix = status.daemonOnline && status.voiceOnline &&
                            (status.osMicMuted || status.osMicPercent < 20);
        if (needOsMicFix) {
            string fixLbl = status.osMicMuted
                ? "OS MIC MUTED — TAP TO FIX"
                : format("OS MIC %d%% — TAP TO BOOST (85%%)", status.osMicPercent);
            gtk_button_set_label(cast(GtkButton*)osMicFixBtn, fixLbl.toStringz());
            gtk_widget_show(osMicFixBtn);
        } else {
            gtk_widget_hide(osMicFixBtn);
        }

        // Order 66 / Unlock button state
        removeCssClass(order66Btn, "btn-danger");
        removeCssClass(order66Btn, "btn-danger-armed");
        removeCssClass(order66Btn, "btn-go");
        if (status.daemonOnline && isLocked) {
            order66ArmExpiresMs = 0;
            gtk_button_set_label(cast(GtkButton*)order66Btn, "UNLOCK");
            addCssClass(order66Btn, "btn-go");
        } else if (order66ArmExpiresMs > nowMs) {
            gtk_button_set_label(cast(GtkButton*)order66Btn, "CONFIRM ORDER 66!");
            addCssClass(order66Btn, "btn-danger-armed");
        } else {
            order66ArmExpiresMs = 0;
            gtk_button_set_label(cast(GtkButton*)order66Btn, "ORDER 66");
            addCssClass(order66Btn, "btn-danger");
        }

        // Inline Say-Go GO / CANCEL buttons & Console Confirm/Abort sensitivity
        if (isSayGo) {
            gtk_widget_show(siriGoBtn);
            gtk_widget_show(siriCancelBtn);
            gtk_widget_set_sensitive(consoleConfirmBtn, 1);
            gtk_widget_set_sensitive(consoleAbortBtn, 1);
        } else {
            gtk_widget_hide(siriGoBtn);
            gtk_widget_hide(siriCancelBtn);
            gtk_widget_set_sensitive(consoleConfirmBtn, 0);
            gtk_widget_set_sensitive(consoleAbortBtn, 0);
        }

        // Footer telemetry (with Magistrate Health Status Cleanup when SHM is unmapped)
        if (status.daemonOnline) {
            bool isMagistrateMode = !status.shmMapped && (
                status.pairedStationsCount >= 1 ||
                status.rootCauseCode == "NO_SHARED_MEMORY" ||
                status.rootCauseCode == "SHM_UNMAPPED"
            );
            string modeHealthSegment = isMagistrateMode
                ? "Mode: MAGISTRATE  |  Health: NOMINAL (REMOTE)"
                : format("ECAT: %s  |  Health: %s", status.ecatBusUp ? "OP" : "OFFLINE", status.rootCauseCode);
            string pollLabel = currentPollIntervalMs <= 150 ? "8.3 Hz (Voice Live)"
                             : (currentPollIntervalMs <= 500 ? "2 Hz (Idle)" : "0.5 Hz (Hidden)");
            string fTxt = format(
                "bobd v%s ONLINE (:12002)  |  Clearance: %s%s  |  RSS: %.1f MB  |  %s  |  Poll: %s",
                status.versionStr,
                status.stationTier,
                status.unrestricted ? " [UNRESTRICTED]" : "",
                status.rssMb,
                modeHealthSegment,
                pollLabel
            );
            gtk_label_set_text(cast(GtkLabel*)footerStatusLbl, fTxt.toStringz());
        } else {
            gtk_label_set_text(cast(GtkLabel*)footerStatusLbl, "bobd on 127.0.0.1:12002 is offline — waiting for service...");
        }

        // Panel Indicator icon & menu labels
        if (indicator !is null) {
            string wantIcon = "mech-bob";
            if (isLocked) wantIcon = "mech-bob-locked";
            else if (status.micMuted) wantIcon = "mech-bob-muted";
            else if (ringMode == RingVisualMode.LISTENING) wantIcon = "mech-bob-listening";

            if (wantIcon != lastIndicatorIcon) {
                lastIndicatorIcon = wantIcon;
                app_indicator_set_icon_full(indicator, wantIcon.toStringz(), stateText.toStringz());
            }
            if (trayMicMuteItem !is null) {
                gtk_menu_item_set_label(
                    cast(GtkMenuItem*)trayMicMuteItem,
                    status.micMuted ? "Microphone: Unmute" : "Microphone: Mute"
                );
            }
            if (trayOrder66Item !is null) {
                gtk_menu_item_set_label(
                    cast(GtkMenuItem*)trayOrder66Item,
                    (status.daemonOnline && isLocked) ? "Unlock Magistrate (SO_PEERCRED)" : "Execute Order 66 Lockdown"
                );
            }
        }
    }

    void handleSingleInstanceCommand(string cmd) {
        string c = cmd.strip().toUpper();
        if (c == "PRESENT") {
            gtk_widget_show(window);
            gtk_window_present(cast(GtkWindow*)window);
        } else if (c == "PRESENT_DECK") {
            switchWorkspaceTab("deck");
            gtk_widget_show(window);
            gtk_window_present(cast(GtkWindow*)window);
        } else if (c == "TOGGLE") {
            if (gtk_widget_get_visible(window) != 0) {
                gtk_widget_hide(window);
            } else {
                gtk_widget_show(window);
                gtk_window_present(cast(GtkWindow*)window);
            }
        } else if (c == "TOGGLE_MIC") {
            client.updateAudioControls(`{"toggle_mic":true}`);
        } else if (c == "ORDER_66") {
            GuiFeedCard card;
            client.sendCommand("Execute Order 66", card, !status.ttsMuted);
            appendFeedCard(card);
        } else if (c == "QUIT") {
            gtk_main_quit();
        }
    }

    void triggerTileIndex(int idx) {
        if (!deck.valid || idx < 0 || idx >= cast(int)deck.slots.length) return;
        int slotNum = tileSlotNums[idx];
        bool confirmNow = deck.slots[idx].armed || (deck.armedSlot > 0 && deck.armedSlot == slotNum);
        GuiFeedCard card;
        GuiDeckSnapshot nextDk;
        if (client.execDeckSlot(slotNum, confirmNow, card, nextDk, !status.ttsMuted)) {
            appendFeedCard(card);
            if (nextDk.valid) deck = nextDk;
        }
        lastRenderedDeckSeq = ulong.max;
        lastDeckPollMs = 0;
        refreshAll(false);
    }

    void selectModuleFilter(string mod) {
        selectedModule = mod;
        auto dk = client.selectDeck("", mod, 0);
        if (dk.valid) deck = dk;
        lastRenderedDeckSeq   = deck.deckSeq;
        lastRenderedArmedSlot = deck.armedSlot;
        renderDeckTiles();
    }
}

private final class StationButtonCtx {
    BobGuiApp app;
    string    aliasName;
    string    endpointUrl;
    this(BobGuiApp a, string al, string ep) {
        app         = a;
        aliasName   = al;
        endpointUrl = ep;
    }
}

// ============================================================================
// Extern(C) GTK3 & Cairo Signal Callbacks
// ============================================================================

private extern(C) void destroyChildCallback(GtkWidget* child, gpointer) nothrow {
    if (child !is null) gtk_widget_destroy(child);
}

private extern(C) gboolean onPeriodicTick(gpointer userData) nothrow {
    auto app = cast(BobGuiApp)userData;
    if (app is null) return 1;
    try {
        app.refreshAll(false);
    } catch (Throwable) {}
    return 1;
}

private extern(C) gboolean onWindowDeleteEvent(GtkWidget* w, GdkEvent*, gpointer userData) nothrow {
    auto app = cast(BobGuiApp)userData;
    if (app !is null && app.enableTray && app.indicator !is null) {
        gtk_widget_hide(w);
        try { app.rearmAdaptivePollTimer(); } catch (Throwable) {}
        return 1; // Intercept close & hide cleanly to panel applet!
    }
    gtk_main_quit();
    return 0;
}

private extern(C) gboolean onRingDraw(GtkWidget* w, cairo_t* cr, gpointer userData) nothrow {
    auto app = cast(BobGuiApp)userData;
    if (cr is null || app is null) return 0;

    int aw = gtk_widget_get_allocated_width(w);
    int ah = gtk_widget_get_allocated_height(w);
    double cx = aw * 0.5;
    double cy = ah * 0.5;
    double rad = ((aw < ah ? aw : ah) * 0.5) - 5.0;
    if (rad < 8.0) rad = 8.0;

    double r = 0.40, g = 0.46, b = 0.55; // OFFLINE slate
    final switch (app.ringMode) {
        case RingVisualMode.OFFLINE:        r = 0.39; g = 0.45; b = 0.55; break;
        case RingVisualMode.READY:          r = 0.22; g = 0.74; b = 0.97; break; // Tactical Cyan #38bdf8
        case RingVisualMode.LISTENING:      r = 0.00; g = 0.90; b = 1.00; break; // Bright Active Cyan
        case RingVisualMode.SPEAKING:       r = 0.13; g = 0.77; b = 0.37; break; // Emerald #22c55e
        case RingVisualMode.SAY_GO_STAGED:  r = 0.96; g = 0.62; b = 0.04; break; // Amber #f59e0b
        case RingVisualMode.ORDER66_LOCKED: r = 0.94; g = 0.27; b = 0.27; break; // Crimson #ef4444
    }

    // Soft ambient halo
    cairo_new_sub_path(cr);
    cairo_set_source_rgba(cr, r, g, b, 0.18);
    cairo_arc(cr, cx, cy, rad + 2.0, 0, TWO_PI);
    cairo_fill(cr);

    // Outer tactical ring
    cairo_new_sub_path(cr);
    cairo_set_source_rgba(cr, r, g, b, 0.95);
    cairo_set_line_width(cr, 3.4);
    cairo_arc(cr, cx, cy, rad, 0, TWO_PI);
    cairo_stroke(cr);

    //Segmented inner reticle ticks
    cairo_set_line_width(cr, 1.8);
    cairo_set_source_rgba(cr, r, g, b, 0.65);
    for (int k = 0; k < 4; ++k) {
        double ang = k * (TWO_PI * 0.25);
        cairo_move_to(cr, cx + cos(ang) * (rad - 6.0), cy + sin(ang) * (rad - 6.0));
        cairo_line_to(cr, cx + cos(ang) * (rad - 2.0), cy + sin(ang) * (rad - 2.0));
        cairo_stroke(cr);
    }

    // Center core
    cairo_new_sub_path(cr);
    cairo_set_source_rgb(cr, r, g, b);
    cairo_arc(cr, cx, cy, rad * 0.34, 0, TWO_PI);
    cairo_fill(cr);

    return 0;
}

private extern(C) gboolean onSiriOrbDraw(GtkWidget* w, cairo_t* cr, gpointer userData) nothrow {
    auto app = cast(BobGuiApp)userData;
    if (cr is null || app is null) return 0;

    int aw = gtk_widget_get_allocated_width(w);
    int ah = gtk_widget_get_allocated_height(w);
    if (aw <= 0 || ah <= 0) return 0;

    // Normalize live mic dBFS (-60 dBFS .. 0 dBFS -> 0.0 .. 1.0)
    double db = app.status.micRmsDbfs;
    double norm = (db + 60.0) / 60.0;
    if (!app.status.daemonOnline || !app.status.voiceOnline || app.status.micMuted) norm = 0.0;
    if (norm < 0.0) norm = 0.0;
    if (norm > 1.0) norm = 1.0;

    bool isAwake = app.status.voiceOnline && !app.status.micMuted &&
                   (app.status.voiceState == "AWAKE_LISTENING" || app.status.voiceState == "PTT_LISTENING");
    bool isSpeak = app.status.ttsPlaying || app.status.voiceState == "SPEAKING";

    double r = 0.22, g = 0.74, b = 0.97; // Cyan
    if (!app.status.daemonOnline || !app.status.voiceOnline) {
        r = 0.40; g = 0.46; b = 0.55;
    } else if (app.status.micMuted || app.status.osMicMuted) {
        r = 0.96; g = 0.62; b = 0.04; // Amber muted
    } else if (isSpeak) {
        r = 0.13; g = 0.77; b = 0.37; // Emerald speaking
    } else if (isAwake) {
        r = 0.00; g = 0.92; b = 1.00; // Electric Siri cyan
    }

    // 1. Siri Pulse Orb on left (center x = 24, y = ah/2)
    double ocx = 24.0;
    double ocy = ah * 0.5;
    double breathe = 0.5 + 0.5 * sin(app.siriPulsePhase);
    double dynBoost = isAwake ? (3.0 + norm * 6.5 + breathe * 2.5) : (norm * 4.0 + breathe * 1.2);
    double haloR = 12.0 + dynBoost;
    if (haloR > 22.0) haloR = 22.0;

    cairo_new_sub_path(cr);
    cairo_set_source_rgba(cr, r, g, b, isAwake ? 0.30 : 0.16);
    cairo_arc(cr, ocx, ocy, haloR, 0, TWO_PI);
    cairo_fill(cr);

    cairo_new_sub_path(cr);
    cairo_set_source_rgba(cr, r, g, b, 0.92);
    cairo_set_line_width(cr, isAwake ? 2.6 : 2.0);
    cairo_arc(cr, ocx, ocy, 11.5 + norm * 2.5, 0, TWO_PI);
    cairo_stroke(cr);

    cairo_new_sub_path(cr);
    cairo_set_source_rgb(cr, r, g, b);
    cairo_arc(cr, ocx, ocy, isAwake ? (5.5 + norm * 2.5) : 4.5, 0, TWO_PI);
    cairo_fill(cr);

    // 2. 16-Segment Live Mic Level Bar (x = 54 .. aw - 6)
    int nSegs = 16;
    double barX0 = 54.0;
    double availW = cast(double)aw - barX0 - 6.0;
    if (availW < 48.0) availW = 48.0;
    double gap = 2.5;
    double segW = (availW - gap * (nSegs - 1)) / nSegs;
    if (segW < 3.0) segW = 3.0;
    double segH = 18.0;
    double segY = (ah - segH) * 0.5;
    int litCount = cast(int)(norm * nSegs + 0.45);

    for (int i = 0; i < nSegs; ++i) {
        double sx = barX0 + i * (segW + gap);
        bool lit = (i < litCount);
        if (lit) {
            if (i >= 13) cairo_set_source_rgba(cr, 0.96, 0.62, 0.04, 0.95);      // Peak amber
            else if (i >= 9) cairo_set_source_rgba(cr, 0.13, 0.77, 0.37, 0.95);  // Nominal speech emerald
            else cairo_set_source_rgba(cr, 0.22, 0.74, 0.97, 0.95);              // Floor/voice cyan
        } else {
            cairo_set_source_rgba(cr, 0.16, 0.21, 0.28, 0.85);
        }
        cairo_rectangle(cr, sx, segY, segW, segH);
        cairo_fill(cr);
    }

    return 0;
}

private extern(C) gboolean onSiriOrbPress(GtkWidget*, GdkEvent*, gpointer userData) nothrow {
    onPttClicked(null, userData);
    return 1;
}

private extern(C) void onOsMicFixClicked(GtkWidget*, gpointer userData) nothrow {
    auto app = cast(BobGuiApp)userData;
    if (app is null) return;
    try {
        app.client.updateAudioControls(`{"mic_muted":false,"unmute_boost_os_mic":true}`);
        app.refreshAll(false);
    } catch (Throwable) {}
}

private extern(C) void onHeaderStationChanged(GtkWidget* cb, gpointer userData) nothrow {
    auto app = cast(BobGuiApp)userData;
    if (app is null || app.suppressSignals) return;
    try {
        const(char)* idPtr = gtk_combo_box_get_active_id(cast(GtkComboBox*)cb);
        if (idPtr is null) return;
        string id = fromStringz(idPtr).idup;
        string dummyMsg;
        if (id == "local") {
            app.client.stationAction("detach", "", "", "", dummyMsg);
        } else {
            app.client.stationAction("attach", id, "", "", dummyMsg);
            app.deck = app.client.selectDeck(id, app.selectedModule, 0);
        }
        app.refreshAll(false);
    } catch (Throwable) {}
}

private extern(C) void onMicMuteClicked(GtkWidget*, gpointer userData) nothrow {
    auto app = cast(BobGuiApp)userData;
    if (app is null) return;
    try {
        bool targetMute = !app.status.micMuted;
        app.client.updateAudioControls(targetMute ? `{"mic_muted":true}` : `{"mic_muted":false}`);
        app.refreshAll(false);
    } catch (Throwable) {}
}

private extern(C) void onPttClicked(GtkWidget*, gpointer userData) nothrow {
    auto app = cast(BobGuiApp)userData;
    if (app is null) return;
    try {
        // Pattern C Touchscreen Tap-to-Talk:
        // First tap plays rising Siri Wake Chime & opens 8.0s PTT_LISTENING capture window;
        // second tap while PTT_LISTENING submits captured speech or cancels early.
        app.client.updateAudioControls(`{"mic_muted":false,"ptt_latch":true}`);
        app.refreshAll(false);
    } catch (Throwable) {}
}

private extern(C) void onOrder66OrUnlockClicked(GtkWidget*, gpointer userData) nothrow {
    auto app = cast(BobGuiApp)userData;
    if (app is null) return;
    try {
        bool isLocked = app.status.order66Active || app.status.stationTier.startsWith("L0");
        if (app.status.daemonOnline && isLocked) {
            string unlockMsg;
            bool ok = app.client.unixAuthUnlock(unlockMsg);
            GuiFeedCard c;
            c.ok          = ok;
            c.query       = "UNLOCK MAGISTRATE (auth.sock SO_PEERCRED)";
            c.reply       = unlockMsg;
            c.dialogState = "IDLE";
            app.appendFeedCard(c);
            app.refreshAll(false);
            return;
        }

        ulong nowMs = nowMonoMs();
        if (app.order66ArmExpiresMs > nowMs) {
            app.order66ArmExpiresMs = 0;
            GuiFeedCard card;
            app.client.sendCommand("Execute Order 66", card, !app.status.ttsMuted);
            app.appendFeedCard(card);
            app.refreshAll(false);
        } else {
            app.order66ArmExpiresMs = nowMs + 4000UL;
            app.updateHeaderAndTrayState(nowMs);
        }
    } catch (Throwable) {}
}

private extern(C) void onSwitchTabDeck(GtkWidget*, gpointer d) nothrow {
    auto app = cast(BobGuiApp)d;
    if (app !is null) { try { app.switchWorkspaceTab("deck"); } catch (Throwable) {} }
}
private extern(C) void onSwitchTabConsole(GtkWidget*, gpointer d) nothrow {
    auto app = cast(BobGuiApp)d;
    if (app !is null) { try { app.switchWorkspaceTab("console"); } catch (Throwable) {} }
}
private extern(C) void onSwitchTabStations(GtkWidget*, gpointer d) nothrow {
    auto app = cast(BobGuiApp)d;
    if (app !is null) { try { app.switchWorkspaceTab("stations"); app.refreshAll(true); } catch (Throwable) {} }
}

private extern(C) void onConfirmGoClicked(GtkWidget*, gpointer d) nothrow {
    auto app = cast(BobGuiApp)d;
    if (app is null) return;
    try {
        GuiFeedCard card;
        if (app.deck.valid && app.deck.armedSlot > 0) {
            GuiDeckSnapshot nextDk;
            app.client.execDeckSlot(app.deck.armedSlot, true, card, nextDk, !app.status.ttsMuted);
            if (nextDk.valid) app.deck = nextDk;
        } else {
            app.client.sendCommand("go", card, !app.status.ttsMuted);
        }
        app.appendFeedCard(card);
        app.refreshAll(false);
    } catch (Throwable) {}
}

private extern(C) void onCancelStagedClicked(GtkWidget*, gpointer d) nothrow {
    auto app = cast(BobGuiApp)d;
    if (app is null) return;
    try {
        GuiFeedCard card;
        app.client.sendCommand("cancel", card, !app.status.ttsMuted);
        app.appendFeedCard(card);
        app.refreshAll(false);
    } catch (Throwable) {}
}

private extern(C) void onQuickSitrepClicked(GtkWidget*, gpointer d) nothrow {
    auto app = cast(BobGuiApp)d;
    if (app is null) return;
    try {
        GuiFeedCard card;
        app.client.sendCommand("give me a full sitrep", card, !app.status.ttsMuted);
        app.appendFeedCard(card);
        app.refreshAll(false);
    } catch (Throwable) {}
}

private extern(C) void onQuickHaltClicked(GtkWidget*, gpointer d) nothrow {
    auto app = cast(BobGuiApp)d;
    if (app is null) return;
    try {
        GuiFeedCard card;
        app.client.sendCommand("halt", card, !app.status.ttsMuted);
        app.appendFeedCard(card);
        app.refreshAll(false);
    } catch (Throwable) {}
}

private extern(C) void onSendCommandClicked(GtkWidget*, gpointer d) nothrow {
    auto app = cast(BobGuiApp)d;
    if (app is null) return;
    try {
        const(char)* p = gtk_entry_get_text(cast(GtkEntry*)app.cmdEntry);
        if (p is null) return;
        string txt = fromStringz(p).idup.strip();
        if (txt.length == 0) return;
        gtk_entry_set_text(cast(GtkEntry*)app.cmdEntry, "");
        GuiFeedCard card;
        app.client.sendCommand(txt, card, !app.status.ttsMuted);
        app.appendFeedCard(card);
        app.refreshAll(false);
    } catch (Throwable) {}
}

private extern(C) void onModAll(GtkWidget*, gpointer d) nothrow    { try { (cast(BobGuiApp)d).selectModuleFilter("ALL"); } catch (Throwable) {} }
private extern(C) void onModHost(GtkWidget*, gpointer d) nothrow   { try { (cast(BobGuiApp)d).selectModuleFilter("HOST"); } catch (Throwable) {} }
private extern(C) void onModMotion(GtkWidget*, gpointer d) nothrow { try { (cast(BobGuiApp)d).selectModuleFilter("MOTION"); } catch (Throwable) {} }
private extern(C) void onModIo(GtkWidget*, gpointer d) nothrow     { try { (cast(BobGuiApp)d).selectModuleFilter("IO"); } catch (Throwable) {} }
private extern(C) void onModRules(GtkWidget*, gpointer d) nothrow  { try { (cast(BobGuiApp)d).selectModuleFilter("RULES"); } catch (Throwable) {} }

private extern(C) void onDeckPrevPage(GtkWidget*, gpointer d) nothrow {
    auto app = cast(BobGuiApp)d;
    if (app is null || !app.deck.valid) return;
    try {
        int want = app.deck.pageIndex > 0 ? (app.deck.pageIndex - 1) : 0;
        auto dk = app.client.selectDeck("", "", want);
        if (dk.valid) app.deck = dk;
        app.renderDeckTiles();
    } catch (Throwable) {}
}

private extern(C) void onDeckNextPage(GtkWidget*, gpointer d) nothrow {
    auto app = cast(BobGuiApp)d;
    if (app is null || !app.deck.valid) return;
    try {
        int want = (app.deck.pageIndex + 1 < app.deck.totalPages) ? (app.deck.pageIndex + 1) : app.deck.pageIndex;
        auto dk = app.client.selectDeck("", "", want);
        if (dk.valid) app.deck = dk;
        app.renderDeckTiles();
    } catch (Throwable) {}
}

private extern(C) void onOpenStudioPortal(GtkWidget*, gpointer d) nothrow {
    auto app = cast(BobGuiApp)d;
    if (app is null) return;
    try {
        string url = app.deck.valid && app.deck.studioPortalUrl.length > 0
            ? app.deck.studioPortalUrl
            : "http://127.0.0.1:12000";
        app.client.openPortalUrl(url);
    } catch (Throwable) {}
}

private extern(C) void onTile0(GtkWidget*, gpointer d) nothrow { try { (cast(BobGuiApp)d).triggerTileIndex(0); } catch (Throwable) {} }
private extern(C) void onTile1(GtkWidget*, gpointer d) nothrow { try { (cast(BobGuiApp)d).triggerTileIndex(1); } catch (Throwable) {} }
private extern(C) void onTile2(GtkWidget*, gpointer d) nothrow { try { (cast(BobGuiApp)d).triggerTileIndex(2); } catch (Throwable) {} }
private extern(C) void onTile3(GtkWidget*, gpointer d) nothrow { try { (cast(BobGuiApp)d).triggerTileIndex(3); } catch (Throwable) {} }
private extern(C) void onTile4(GtkWidget*, gpointer d) nothrow { try { (cast(BobGuiApp)d).triggerTileIndex(4); } catch (Throwable) {} }
private extern(C) void onTile5(GtkWidget*, gpointer d) nothrow { try { (cast(BobGuiApp)d).triggerTileIndex(5); } catch (Throwable) {} }
private extern(C) void onTile6(GtkWidget*, gpointer d) nothrow { try { (cast(BobGuiApp)d).triggerTileIndex(6); } catch (Throwable) {} }
private extern(C) void onTile7(GtkWidget*, gpointer d) nothrow { try { (cast(BobGuiApp)d).triggerTileIndex(7); } catch (Throwable) {} }
private extern(C) void onTile8(GtkWidget*, gpointer d) nothrow { try { (cast(BobGuiApp)d).triggerTileIndex(8); } catch (Throwable) {} }

private extern(C) void onPairStationClicked(GtkWidget*, gpointer d) nothrow {
    auto app = cast(BobGuiApp)d;
    if (app is null) return;
    try {
        string al  = fromStringz(gtk_entry_get_text(cast(GtkEntry*)app.pairAliasEntry)).idup.strip();
        string ep  = fromStringz(gtk_entry_get_text(cast(GtkEntry*)app.pairHostEntry)).idup.strip();
        string pin = fromStringz(gtk_entry_get_text(cast(GtkEntry*)app.pairPinEntry)).idup.strip();
        if (al.length == 0 || ep.length == 0 || pin.length != 6) {
            gtk_label_set_text(cast(GtkLabel*)app.pairFeedbackLbl, "Provide Alias, Host:Port, and exact 6-digit PIN.");
            return;
        }
        string msg;
        bool ok = app.client.stationAction("pair", al, ep, pin, msg);
        gtk_label_set_text(cast(GtkLabel*)app.pairFeedbackLbl, msg.toStringz());
        if (ok) {
            gtk_entry_set_text(cast(GtkEntry*)app.pairPinEntry, "");
            app.refreshAll(true);
        }
    } catch (Throwable) {}
}

private extern(C) void onSyncAllStationsClicked(GtkWidget*, gpointer d) nothrow {
    auto app = cast(BobGuiApp)d;
    if (app is null) return;
    try {
        size_t synced = 0;
        string dummy;
        foreach (ref st; app.stations) {
            if (app.client.stationAction("sync", st.aliasName, "", "", dummy)) synced++;
        }
        if (app.pairFeedbackLbl !is null) {
            gtk_label_set_text(cast(GtkLabel*)app.pairFeedbackLbl,
                format("Synced /api/bob/manifest across %u/%u paired stations.", synced, app.stations.length).toStringz());
        }
        app.refreshAll(true);
    } catch (Throwable) {}
}

private extern(C) void onStationRowAttach(GtkWidget*, gpointer d) nothrow {
    auto ctx = cast(StationButtonCtx)d;
    if (ctx is null) return;
    try {
        string msg;
        ctx.app.client.stationAction("attach", ctx.aliasName, "", "", msg);
        ctx.app.deck = ctx.app.client.selectDeck(ctx.aliasName, ctx.app.selectedModule, 0);
        ctx.app.switchWorkspaceTab("deck");
        ctx.app.refreshAll(true);
    } catch (Throwable) {}
}

private extern(C) void onStationRowSync(GtkWidget*, gpointer d) nothrow {
    auto ctx = cast(StationButtonCtx)d;
    if (ctx is null) return;
    try {
        string msg;
        ctx.app.client.stationAction("sync", ctx.aliasName, "", "", msg);
        gtk_label_set_text(cast(GtkLabel*)ctx.app.pairFeedbackLbl, msg.toStringz());
        ctx.app.refreshAll(true);
    } catch (Throwable) {}
}

private extern(C) void onStationRowPortal(GtkWidget*, gpointer d) nothrow {
    auto ctx = cast(StationButtonCtx)d;
    if (ctx is null) return;
    try {
        string url = ctx.endpointUrl.length > 0 ? ctx.endpointUrl : "http://127.0.0.1:12000";
        ctx.app.client.openPortalUrl(url);
    } catch (Throwable) {}
}

private extern(C) void onStationRowUnpair(GtkWidget*, gpointer d) nothrow {
    auto ctx = cast(StationButtonCtx)d;
    if (ctx is null) return;
    try {
        string msg;
        ctx.app.client.stationAction("unpair", ctx.aliasName, "", "", msg);
        gtk_label_set_text(cast(GtkLabel*)ctx.app.pairFeedbackLbl, msg.toStringz());
        ctx.app.refreshAll(true);
    } catch (Throwable) {}
}

private extern(C) void onVoicePillAlan(GtkWidget*, gpointer d) nothrow {
    auto app = cast(BobGuiApp)d;
    if (app !is null) { try { app.client.setPreferredVoice("alan"); app.refreshAll(false); } catch (Throwable) {} }
}

private extern(C) void onVoicePillRyan(GtkWidget*, gpointer d) nothrow {
    auto app = cast(BobGuiApp)d;
    if (app !is null) { try { app.client.setPreferredVoice("ryan"); app.refreshAll(false); } catch (Throwable) {} }
}

private extern(C) void onTtsMuteClicked(GtkWidget*, gpointer d) nothrow {
    auto app = cast(BobGuiApp)d;
    if (app is null) return;
    try {
        bool targetMute = !app.status.ttsMuted;
        app.client.updateAudioControls(targetMute ? `{"tts_muted":true}` : `{"tts_muted":false}`);
        app.refreshAll(false);
    } catch (Throwable) {}
}

private extern(C) void onTrayToggleWindow(GtkWidget*, gpointer d) nothrow {
    auto app = cast(BobGuiApp)d;
    if (app is null) return;
    try {
        app.handleSingleInstanceCommand("TOGGLE");
        app.rearmAdaptivePollTimer();
    } catch (Throwable) {}
}

private extern(C) void onTrayMicAuto(GtkWidget*, gpointer d) nothrow {
    auto app = cast(BobGuiApp)d;
    if (app !is null) { try { app.client.updateAudioControls(`{"mic_source":"auto"}`); app.refreshAll(false); } catch (Throwable) {} }
}
private extern(C) void onTrayMicInternal(GtkWidget*, gpointer d) nothrow {
    auto app = cast(BobGuiApp)d;
    if (app !is null) { try { app.client.updateAudioControls(`{"mic_source":"internal"}`); app.refreshAll(false); } catch (Throwable) {} }
}
private extern(C) void onTrayMicBluetooth(GtkWidget*, gpointer d) nothrow {
    auto app = cast(BobGuiApp)d;
    if (app !is null) { try { app.client.updateAudioControls(`{"mic_source":"bluetooth"}`); app.refreshAll(false); } catch (Throwable) {} }
}

private extern(C) void onTrayOrder66Immediate(GtkWidget*, gpointer d) nothrow {
    auto app = cast(BobGuiApp)d;
    if (app is null) return;
    try {
        bool isLocked = app.status.order66Active || app.status.stationTier.startsWith("L0");
        if (app.status.daemonOnline && isLocked) {
            string msg;
            app.client.unixAuthUnlock(msg);
        } else {
            GuiFeedCard card;
            app.client.sendCommand("Execute Order 66", card, !app.status.ttsMuted);
            app.appendFeedCard(card);
        }
        app.refreshAll(false);
    } catch (Throwable) {}
}

private extern(C) void onTrayQuitGui(GtkWidget*, gpointer) nothrow {
    gtk_main_quit();
}

// ============================================================================
// Entry Point (`mech-bob-gui`)
// ============================================================================
int main(string[] args) {
    bool startMinimized = false;
    bool enableTray     = true;
    bool wantToggle     = false;
    bool wantDeck       = false;
    bool wantToggleMic  = false;
    bool wantOrder66    = false;

    foreach (a; args[1 .. $]) {
        string s = a.strip();
        if (s == "--version" || s == "-v") {
            printf("mech-bob-gui v%.*s [Goldmont SSE4.2 | Native GTK3/Cairo | Zero-Electron]\n",
                   cast(int)BOB_GUI_VERSION.length, BOB_GUI_VERSION.ptr);
            return 0;
        }
        if (s == "--help" || s == "-h" || s == "help") {
            string h = buildGuiHelpText();
            printf("%.*s", cast(int)h.length, h.ptr);
            return 0;
        }
        if (s == "--check-libs") {
            string dlErrChk;
            if (!loadGtk3AndCairo(dlErrChk)) {
                fprintf(stderr, "[FAIL] %.*s\n", cast(int)dlErrChk.length, dlErrChk.ptr);
                return 1;
            }
            printf("[PASS] Loaded GTK3 + Cairo dynamic symbols (appindicator=%s)\n",
                   g_appIndicatorLoaded ? "yes".ptr : "no".ptr);
            return 0;
        }
        if (s == "--minimized" || s == "--tray") startMinimized = true;
        else if (s == "--no-tray") enableTray = false;
        else if (s == "--toggle") wantToggle = true;
        else if (s == "--deck") wantDeck = true;
        else if (s == "--toggle-mic") wantToggleMic = true;
        else if (s == "--order-66") wantOrder66 = true;
    }

    string sockPath = resolveGuiSingleInstanceSocketPath();
    auto client     = new BobDaemonClient();

    // One-shot Desktop Action flags (--toggle-mic / --order-66) work even headless!
    if (wantToggleMic) {
        if (!sendToRunningGuiInstance(sockPath, "TOGGLE_MIC")) {
            client.updateAudioControls(`{"toggle_mic":true}`);
        }
        return 0;
    }
    if (wantOrder66) {
        if (!sendToRunningGuiInstance(sockPath, "ORDER_66")) {
            GuiFeedCard dummy;
            client.sendCommand("Execute Order 66", dummy, false);
        }
        return 0;
    }

    // Single-instance activation check before loading GTK
    string activateCmd = wantToggle ? "TOGGLE" : (wantDeck ? "PRESENT_DECK" : "PRESENT");
    if (sendToRunningGuiInstance(sockPath, startMinimized ? "NOP" : activateCmd)) {
        return 0;
    }

    string dlErr;
    if (!loadGtk3AndCairo(dlErr)) {
        fprintf(stderr, "[mech-bob-gui] %.*s\n", cast(int)dlErr.length, dlErr.ptr);
        return 1;
    }

    int argc = 0;
    char** argv = null;
    if (gtk_init_check(&argc, &argv) == 0) {
        fprintf(stderr, "[mech-bob-gui] No active X11/Wayland graphical display ($DISPLAY / $WAYLAND_DISPLAY).\n");
        return 1;
    }

    // Force GTK3 dark theme preference across all native popups, menus, and tooltips
    auto gtkSettings = gtk_settings_get_default();
    if (gtkSettings !is null) {
        g_object_set(cast(gpointer)gtkSettings, "gtk-application-prefer-dark-theme".ptr, cast(gint)1, null);
    }

    auto ipc = new SingleInstanceServer(sockPath);
    ipc.start();
    scope (exit) ipc.stop();

    auto app = new BobGuiApp(client, ipc, enableTray, startMinimized);
    app.buildUi();
    if (wantDeck) app.switchWorkspaceTab("deck");

    gtk_main();
    return 0;
}
