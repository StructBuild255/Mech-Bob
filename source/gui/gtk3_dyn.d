module gui.gtk3_dyn;

// ============================================================================
// Mech-Bob v0.7.4 — Zero-Header Dynamic GTK3 / Cairo / Ayatana-AppIndicator3
// C ABI Loader (`dlopen` + `dlsym` against standard Debian runtime `.so`s)
// ============================================================================

import core.sys.posix.dlfcn : dlopen, dlsym, RTLD_LAZY, RTLD_GLOBAL;

// Opaque GTK / GDK / Cairo / AppIndicator handles
struct GtkWidget;
struct GtkWindow;
struct GtkContainer;
struct GtkBox;
struct GtkGrid;
struct GtkStack;
struct GtkScrolledWindow;
struct GtkLabel;
struct GtkButton;
struct GtkToggleButton;
struct GtkComboBox;
struct GtkComboBoxText;
struct GtkEntry;
struct GtkDrawingArea;
struct GtkMenu;
struct GtkMenuShell;
struct GtkMenuItem;
struct GtkCssProvider;
struct GtkStyleContext;
struct GtkIconTheme;
struct GtkSettings;
struct GdkScreen;
struct GdkEvent;
struct GError;
struct cairo_t;
struct AppIndicator;

struct cairo_text_extents_t {
    double x_bearing = 0;
    double y_bearing = 0;
    double width = 0;
    double height = 0;
    double x_advance = 0;
    double y_advance = 0;
}

alias gboolean    = int;
alias guint       = uint;
alias gint        = int;
alias gulong      = ulong;
alias gpointer    = void*;
alias GCallback   = extern(C) void function();
alias GSourceFunc = extern(C) gboolean function(gpointer userData);
alias GtkCallback = extern(C) void function(GtkWidget* widget, gpointer data);

// GTK3 & Cairo Constants
enum int GTK_WINDOW_TOPLEVEL             = 0;
enum int GTK_ORIENTATION_HORIZONTAL      = 0;
enum int GTK_ORIENTATION_VERTICAL        = 1;
enum int GTK_POLICY_AUTOMATIC            = 1;
enum int GTK_POLICY_NEVER                = 2;
enum int GTK_STACK_TRANSITION_CROSSFADE  = 1;
enum uint GTK_STYLE_PROVIDER_PRIORITY_APPLICATION = 600;
enum int GDK_BUTTON_PRESS_MASK           = 1 << 8;
enum int GDK_BUTTON_RELEASE_MASK         = 1 << 9;

enum int CAIRO_FONT_SLANT_NORMAL         = 0;
enum int CAIRO_FONT_WEIGHT_NORMAL        = 0;
enum int CAIRO_FONT_WEIGHT_BOLD          = 1;

enum int APP_INDICATOR_CATEGORY_APPLICATION_STATUS = 0;
enum int APP_INDICATOR_STATUS_PASSIVE    = 0;
enum int APP_INDICATOR_STATUS_ACTIVE     = 1;
enum int APP_INDICATOR_STATUS_ATTENTION  = 2;

extern(C) nothrow {
    // GLib & GObject
    __gshared guint function(guint intervalMs, GSourceFunc fn, gpointer data) g_timeout_add;
    __gshared guint function(GSourceFunc fn, gpointer data) g_idle_add;
    __gshared gboolean function(guint tag) g_source_remove;
    __gshared void function(gpointer mem) g_free;
    __gshared void function(const(char)* prgname) g_set_prgname;
    __gshared void function(const(char)* applicationName) g_set_application_name;
    __gshared gulong function(
        gpointer instance,
        const(char)* detailedSignal,
        GCallback cHandler,
        gpointer data,
        gpointer destroyData,
        int connectFlags
    ) g_signal_connect_data;
    __gshared void function(gpointer object, const(char)* firstPropName, ...) g_object_set;

    // GDK
    __gshared GdkScreen* function() gdk_screen_get_default;

    // Cairo
    __gshared void function(cairo_t* cr, double r, double g, double b) cairo_set_source_rgb;
    __gshared void function(cairo_t* cr, double r, double g, double b, double a) cairo_set_source_rgba;
    __gshared void function(cairo_t* cr, double width) cairo_set_line_width;
    __gshared void function(cairo_t* cr, double xc, double yc, double radius, double angle1, double angle2) cairo_arc;
    __gshared void function(cairo_t* cr, double x, double y, double width, double height) cairo_rectangle;
    __gshared void function(cairo_t* cr) cairo_stroke;
    __gshared void function(cairo_t* cr) cairo_fill;
    __gshared void function(cairo_t* cr, double x, double y) cairo_move_to;
    __gshared void function(cairo_t* cr, double x, double y) cairo_line_to;
    __gshared void function(cairo_t* cr, const(char)* family, int slant, int weight) cairo_select_font_face;
    __gshared void function(cairo_t* cr, double size) cairo_set_font_size;
    __gshared void function(cairo_t* cr, const(char)* utf8) cairo_show_text;
    __gshared void function(cairo_t* cr, const(char)* utf8, cairo_text_extents_t* extents) cairo_text_extents;
    __gshared void function(cairo_t* cr) cairo_new_sub_path;
    __gshared void function(cairo_t* cr) cairo_close_path;

    // GTK3 Core & Widgets
    __gshared gboolean function(int* argc, char*** argv) gtk_init_check;
    __gshared GtkSettings* function() gtk_settings_get_default;
    __gshared void function() gtk_main;
    __gshared void function() gtk_main_quit;

    __gshared GtkWidget* function(int winType) gtk_window_new;
    __gshared void function(GtkWindow* win, const(char)* title) gtk_window_set_title;
    __gshared void function(GtkWindow* win, gint width, gint height) gtk_window_set_default_size;
    __gshared void function(GtkWindow* win, const(char)* name) gtk_window_set_icon_name;
    __gshared void function(GtkWindow* win, const(char)* wmclassName, const(char)* wmclassClass) gtk_window_set_wmclass;
    __gshared void function(GtkWindow* win) gtk_window_present;

    __gshared void function(GtkWidget* w) gtk_widget_show_all;
    __gshared void function(GtkWidget* w) gtk_widget_show;
    __gshared void function(GtkWidget* w) gtk_widget_hide;
    __gshared gboolean function(GtkWidget* w) gtk_widget_get_visible;
    __gshared void function(GtkWidget* w) gtk_widget_queue_draw;
    __gshared void function(GtkWidget* w, gboolean sensitive) gtk_widget_set_sensitive;
    __gshared void function(GtkWidget* w, gint width, gint height) gtk_widget_set_size_request;
    __gshared void function(GtkWidget* w, gboolean expand) gtk_widget_set_hexpand;
    __gshared void function(GtkWidget* w, gboolean expand) gtk_widget_set_vexpand;
    __gshared void function(GtkWidget* w, const(char)* text) gtk_widget_set_tooltip_text;
    __gshared void function(GtkWidget* w, gint events) gtk_widget_add_events;
    __gshared void function(GtkWidget* w) gtk_widget_destroy;
    __gshared gint function(GtkWidget* w) gtk_widget_get_allocated_width;
    __gshared gint function(GtkWidget* w) gtk_widget_get_allocated_height;

    __gshared GtkStyleContext* function(GtkWidget* w) gtk_widget_get_style_context;
    __gshared void function(GdkScreen* screen, void* provider, guint priority) gtk_style_context_add_provider_for_screen;
    __gshared void function(GtkStyleContext* ctx, const(char)* className) gtk_style_context_add_class;
    __gshared void function(GtkStyleContext* ctx, const(char)* className) gtk_style_context_remove_class;
    __gshared GtkCssProvider* function() gtk_css_provider_new;
    __gshared gboolean function(GtkCssProvider* provider, const(char)* data, ptrdiff_t len, GError** err) gtk_css_provider_load_from_data;

    __gshared GtkIconTheme* function() gtk_icon_theme_get_default;
    __gshared void function(GtkIconTheme* theme, const(char)* path) gtk_icon_theme_append_search_path;

    __gshared GtkWidget* function(int orientation, gint spacing) gtk_box_new;
    __gshared void function(GtkBox* box, GtkWidget* child, gboolean expand, gboolean fill, guint padding) gtk_box_pack_start;
    __gshared void function(GtkBox* box, GtkWidget* child, gboolean expand, gboolean fill, guint padding) gtk_box_pack_end;

    __gshared GtkWidget* function() gtk_grid_new;
    __gshared void function(GtkGrid* grid, GtkWidget* child, gint left, gint top, gint width, gint height) gtk_grid_attach;
    __gshared void function(GtkGrid* grid, guint spacing) gtk_grid_set_row_spacing;
    __gshared void function(GtkGrid* grid, guint spacing) gtk_grid_set_column_spacing;
    __gshared void function(GtkGrid* grid, gboolean homogeneous) gtk_grid_set_row_homogeneous;
    __gshared void function(GtkGrid* grid, gboolean homogeneous) gtk_grid_set_column_homogeneous;

    __gshared GtkWidget* function() gtk_stack_new;
    __gshared void function(GtkStack* stack, GtkWidget* child, const(char)* name) gtk_stack_add_named;
    __gshared void function(GtkStack* stack, const(char)* name) gtk_stack_set_visible_child_name;
    __gshared void function(GtkStack* stack, int transition) gtk_stack_set_transition_type;

    __gshared GtkWidget* function(void* hadj, void* vadj) gtk_scrolled_window_new;
    __gshared void function(GtkScrolledWindow* sw, int hpol, int vpol) gtk_scrolled_window_set_policy;

    __gshared void function(GtkContainer* container, GtkWidget* widget) gtk_container_add;
    __gshared void function(GtkContainer* container, GtkWidget* widget) gtk_container_remove;
    __gshared void function(GtkContainer* container, GtkCallback cb, gpointer cbData) gtk_container_foreach;
    __gshared void function(GtkContainer* container, guint borderWidth) gtk_container_set_border_width;

    __gshared GtkWidget* function(const(char)* str) gtk_label_new;
    __gshared void function(GtkLabel* lbl, const(char)* str) gtk_label_set_text;
    __gshared void function(GtkLabel* lbl, float xalign) gtk_label_set_xalign;
    __gshared void function(GtkLabel* lbl, gboolean wrap) gtk_label_set_line_wrap;
    __gshared void function(GtkLabel* lbl, gboolean setting) gtk_label_set_selectable;

    __gshared GtkWidget* function(const(char)* label) gtk_button_new_with_label;
    __gshared void function(GtkButton* btn, const(char)* label) gtk_button_set_label;

    __gshared GtkWidget* function(const(char)* label) gtk_toggle_button_new_with_label;
    __gshared gboolean function(GtkToggleButton* tb) gtk_toggle_button_get_active;
    __gshared void function(GtkToggleButton* tb, gboolean isActive) gtk_toggle_button_set_active;

    __gshared GtkWidget* function() gtk_combo_box_text_new;
    __gshared void function(GtkComboBoxText* cb, const(char)* id, const(char)* text) gtk_combo_box_text_append;
    __gshared void function(GtkComboBoxText* cb) gtk_combo_box_text_remove_all;
    __gshared const(char)* function(GtkComboBox* cb) gtk_combo_box_get_active_id;
    __gshared gboolean function(GtkComboBox* cb, const(char)* activeId) gtk_combo_box_set_active_id;

    __gshared GtkWidget* function() gtk_entry_new;
    __gshared const(char)* function(GtkEntry* entry) gtk_entry_get_text;
    __gshared void function(GtkEntry* entry, const(char)* text) gtk_entry_set_text;
    __gshared void function(GtkEntry* entry, const(char)* text) gtk_entry_set_placeholder_text;
    __gshared void function(GtkEntry* entry, gboolean visible) gtk_entry_set_visibility;

    __gshared GtkWidget* function() gtk_drawing_area_new;

    __gshared GtkWidget* function() gtk_menu_new;
    __gshared GtkWidget* function(const(char)* label) gtk_menu_item_new_with_label;
    __gshared void function(GtkMenuItem* item, const(char)* label) gtk_menu_item_set_label;
    __gshared GtkWidget* function() gtk_separator_menu_item_new;
    __gshared void function(GtkMenuShell* shell, GtkWidget* child) gtk_menu_shell_append;

    // Optional Ayatana AppIndicator3 / AppIndicator3
    __gshared AppIndicator* function(const(char)* id, const(char)* iconName, int category) app_indicator_new;
    __gshared void function(AppIndicator* self, int status) app_indicator_set_status;
    __gshared void function(AppIndicator* self, GtkMenu* menu) app_indicator_set_menu;
    __gshared void function(AppIndicator* self, const(char)* iconName, const(char)* iconDesc) app_indicator_set_icon_full;
    __gshared void function(AppIndicator* self, const(char)* iconThemePath) app_indicator_set_icon_theme_path;
    __gshared void function(AppIndicator* self, const(char)* title) app_indicator_set_title;
}

__gshared bool g_appIndicatorLoaded = false;

private bool loadSym(T)(void* handle, const(char)* name, ref T fnPtr) nothrow {
    void* p = dlsym(handle, name);
    if (p is null) return false;
    fnPtr = cast(T)p;
    return true;
}

bool loadGtk3AndCairo(out string errOut) nothrow {
    errOut = "";
    void* hGlib = dlopen("libglib-2.0.so.0", RTLD_LAZY | RTLD_GLOBAL);
    void* hGobj = dlopen("libgobject-2.0.so.0", RTLD_LAZY | RTLD_GLOBAL);
    void* hGdk  = dlopen("libgdk-3.so.0", RTLD_LAZY | RTLD_GLOBAL);
    void* hCai  = dlopen("libcairo.so.2", RTLD_LAZY | RTLD_GLOBAL);
    void* hGtk  = dlopen("libgtk-3.so.0", RTLD_LAZY | RTLD_GLOBAL);

    if (hGlib is null || hGobj is null || hGdk is null || hCai is null || hGtk is null) {
        errOut = "Required GTK3/Cairo shared libraries (libgtk-3.so.0 / libcairo.so.2) are not installed.";
        return false;
    }

    bool ok = true;
    ok = ok && loadSym(hGlib, "g_timeout_add", g_timeout_add);
    ok = ok && loadSym(hGlib, "g_idle_add", g_idle_add);
    ok = ok && loadSym(hGlib, "g_source_remove", g_source_remove);
    ok = ok && loadSym(hGlib, "g_free", g_free);
    ok = ok && loadSym(hGlib, "g_set_prgname", g_set_prgname);
    ok = ok && loadSym(hGlib, "g_set_application_name", g_set_application_name);
    ok = ok && loadSym(hGobj, "g_signal_connect_data", g_signal_connect_data);
    ok = ok && loadSym(hGobj, "g_object_set", g_object_set);
    ok = ok && loadSym(hGdk,  "gdk_screen_get_default", gdk_screen_get_default);

    ok = ok && loadSym(hCai, "cairo_set_source_rgb", cairo_set_source_rgb);
    ok = ok && loadSym(hCai, "cairo_set_source_rgba", cairo_set_source_rgba);
    ok = ok && loadSym(hCai, "cairo_set_line_width", cairo_set_line_width);
    ok = ok && loadSym(hCai, "cairo_arc", cairo_arc);
    ok = ok && loadSym(hCai, "cairo_rectangle", cairo_rectangle);
    ok = ok && loadSym(hCai, "cairo_stroke", cairo_stroke);
    ok = ok && loadSym(hCai, "cairo_fill", cairo_fill);
    ok = ok && loadSym(hCai, "cairo_move_to", cairo_move_to);
    ok = ok && loadSym(hCai, "cairo_line_to", cairo_line_to);
    ok = ok && loadSym(hCai, "cairo_select_font_face", cairo_select_font_face);
    ok = ok && loadSym(hCai, "cairo_set_font_size", cairo_set_font_size);
    ok = ok && loadSym(hCai, "cairo_show_text", cairo_show_text);
    ok = ok && loadSym(hCai, "cairo_text_extents", cairo_text_extents);
    ok = ok && loadSym(hCai, "cairo_new_sub_path", cairo_new_sub_path);
    ok = ok && loadSym(hCai, "cairo_close_path", cairo_close_path);

    ok = ok && loadSym(hGtk, "gtk_init_check", gtk_init_check);
    ok = ok && loadSym(hGtk, "gtk_settings_get_default", gtk_settings_get_default);
    ok = ok && loadSym(hGtk, "gtk_main", gtk_main);
    ok = ok && loadSym(hGtk, "gtk_main_quit", gtk_main_quit);
    ok = ok && loadSym(hGtk, "gtk_window_new", gtk_window_new);
    ok = ok && loadSym(hGtk, "gtk_window_set_title", gtk_window_set_title);
    ok = ok && loadSym(hGtk, "gtk_window_set_default_size", gtk_window_set_default_size);
    ok = ok && loadSym(hGtk, "gtk_window_set_icon_name", gtk_window_set_icon_name);
    ok = ok && loadSym(hGtk, "gtk_window_set_wmclass", gtk_window_set_wmclass);
    ok = ok && loadSym(hGtk, "gtk_window_present", gtk_window_present);
    ok = ok && loadSym(hGtk, "gtk_widget_show_all", gtk_widget_show_all);
    ok = ok && loadSym(hGtk, "gtk_widget_show", gtk_widget_show);
    ok = ok && loadSym(hGtk, "gtk_widget_hide", gtk_widget_hide);
    ok = ok && loadSym(hGtk, "gtk_widget_get_visible", gtk_widget_get_visible);
    ok = ok && loadSym(hGtk, "gtk_widget_queue_draw", gtk_widget_queue_draw);
    ok = ok && loadSym(hGtk, "gtk_widget_set_sensitive", gtk_widget_set_sensitive);
    ok = ok && loadSym(hGtk, "gtk_widget_set_size_request", gtk_widget_set_size_request);
    ok = ok && loadSym(hGtk, "gtk_widget_set_hexpand", gtk_widget_set_hexpand);
    ok = ok && loadSym(hGtk, "gtk_widget_set_vexpand", gtk_widget_set_vexpand);
    ok = ok && loadSym(hGtk, "gtk_widget_set_tooltip_text", gtk_widget_set_tooltip_text);
    ok = ok && loadSym(hGtk, "gtk_widget_add_events", gtk_widget_add_events);
    ok = ok && loadSym(hGtk, "gtk_widget_destroy", gtk_widget_destroy);
    ok = ok && loadSym(hGtk, "gtk_widget_get_allocated_width", gtk_widget_get_allocated_width);
    ok = ok && loadSym(hGtk, "gtk_widget_get_allocated_height", gtk_widget_get_allocated_height);
    ok = ok && loadSym(hGtk, "gtk_widget_get_style_context", gtk_widget_get_style_context);
    ok = ok && loadSym(hGtk, "gtk_style_context_add_provider_for_screen", gtk_style_context_add_provider_for_screen);
    ok = ok && loadSym(hGtk, "gtk_style_context_add_class", gtk_style_context_add_class);
    ok = ok && loadSym(hGtk, "gtk_style_context_remove_class", gtk_style_context_remove_class);
    ok = ok && loadSym(hGtk, "gtk_css_provider_new", gtk_css_provider_new);
    ok = ok && loadSym(hGtk, "gtk_css_provider_load_from_data", gtk_css_provider_load_from_data);
    ok = ok && loadSym(hGtk, "gtk_icon_theme_get_default", gtk_icon_theme_get_default);
    ok = ok && loadSym(hGtk, "gtk_icon_theme_append_search_path", gtk_icon_theme_append_search_path);
    ok = ok && loadSym(hGtk, "gtk_box_new", gtk_box_new);
    ok = ok && loadSym(hGtk, "gtk_box_pack_start", gtk_box_pack_start);
    ok = ok && loadSym(hGtk, "gtk_box_pack_end", gtk_box_pack_end);
    ok = ok && loadSym(hGtk, "gtk_grid_new", gtk_grid_new);
    ok = ok && loadSym(hGtk, "gtk_grid_attach", gtk_grid_attach);
    ok = ok && loadSym(hGtk, "gtk_grid_set_row_spacing", gtk_grid_set_row_spacing);
    ok = ok && loadSym(hGtk, "gtk_grid_set_column_spacing", gtk_grid_set_column_spacing);
    ok = ok && loadSym(hGtk, "gtk_grid_set_row_homogeneous", gtk_grid_set_row_homogeneous);
    ok = ok && loadSym(hGtk, "gtk_grid_set_column_homogeneous", gtk_grid_set_column_homogeneous);
    ok = ok && loadSym(hGtk, "gtk_stack_new", gtk_stack_new);
    ok = ok && loadSym(hGtk, "gtk_stack_add_named", gtk_stack_add_named);
    ok = ok && loadSym(hGtk, "gtk_stack_set_visible_child_name", gtk_stack_set_visible_child_name);
    ok = ok && loadSym(hGtk, "gtk_stack_set_transition_type", gtk_stack_set_transition_type);
    ok = ok && loadSym(hGtk, "gtk_scrolled_window_new", gtk_scrolled_window_new);
    ok = ok && loadSym(hGtk, "gtk_scrolled_window_set_policy", gtk_scrolled_window_set_policy);
    ok = ok && loadSym(hGtk, "gtk_container_add", gtk_container_add);
    ok = ok && loadSym(hGtk, "gtk_container_remove", gtk_container_remove);
    ok = ok && loadSym(hGtk, "gtk_container_foreach", gtk_container_foreach);
    ok = ok && loadSym(hGtk, "gtk_container_set_border_width", gtk_container_set_border_width);
    ok = ok && loadSym(hGtk, "gtk_label_new", gtk_label_new);
    ok = ok && loadSym(hGtk, "gtk_label_set_text", gtk_label_set_text);
    ok = ok && loadSym(hGtk, "gtk_label_set_xalign", gtk_label_set_xalign);
    ok = ok && loadSym(hGtk, "gtk_label_set_line_wrap", gtk_label_set_line_wrap);
    ok = ok && loadSym(hGtk, "gtk_label_set_selectable", gtk_label_set_selectable);
    ok = ok && loadSym(hGtk, "gtk_button_new_with_label", gtk_button_new_with_label);
    ok = ok && loadSym(hGtk, "gtk_button_set_label", gtk_button_set_label);
    ok = ok && loadSym(hGtk, "gtk_toggle_button_new_with_label", gtk_toggle_button_new_with_label);
    ok = ok && loadSym(hGtk, "gtk_toggle_button_get_active", gtk_toggle_button_get_active);
    ok = ok && loadSym(hGtk, "gtk_toggle_button_set_active", gtk_toggle_button_set_active);
    ok = ok && loadSym(hGtk, "gtk_combo_box_text_new", gtk_combo_box_text_new);
    ok = ok && loadSym(hGtk, "gtk_combo_box_text_append", gtk_combo_box_text_append);
    ok = ok && loadSym(hGtk, "gtk_combo_box_text_remove_all", gtk_combo_box_text_remove_all);
    ok = ok && loadSym(hGtk, "gtk_combo_box_get_active_id", gtk_combo_box_get_active_id);
    ok = ok && loadSym(hGtk, "gtk_combo_box_set_active_id", gtk_combo_box_set_active_id);
    ok = ok && loadSym(hGtk, "gtk_entry_new", gtk_entry_new);
    ok = ok && loadSym(hGtk, "gtk_entry_get_text", gtk_entry_get_text);
    ok = ok && loadSym(hGtk, "gtk_entry_set_text", gtk_entry_set_text);
    ok = ok && loadSym(hGtk, "gtk_entry_set_placeholder_text", gtk_entry_set_placeholder_text);
    ok = ok && loadSym(hGtk, "gtk_entry_set_visibility", gtk_entry_set_visibility);
    ok = ok && loadSym(hGtk, "gtk_drawing_area_new", gtk_drawing_area_new);
    ok = ok && loadSym(hGtk, "gtk_menu_new", gtk_menu_new);
    ok = ok && loadSym(hGtk, "gtk_menu_item_new_with_label", gtk_menu_item_new_with_label);
    ok = ok && loadSym(hGtk, "gtk_menu_item_set_label", gtk_menu_item_set_label);
    ok = ok && loadSym(hGtk, "gtk_separator_menu_item_new", gtk_separator_menu_item_new);
    ok = ok && loadSym(hGtk, "gtk_menu_shell_append", gtk_menu_shell_append);

    if (!ok) {
        errOut = "Failed to bind one or more required GTK3/Cairo symbols.";
        return false;
    }

    // Optional AppIndicator3 panel applet library (Ayatana first, legacy fallback second)
    void* hInd = dlopen("libayatana-appindicator3.so.1", RTLD_LAZY | RTLD_GLOBAL);
    if (hInd is null) {
        hInd = dlopen("libappindicator3.so.1", RTLD_LAZY | RTLD_GLOBAL);
    }
    if (hInd !is null) {
        bool indOk = true;
        indOk = indOk && loadSym(hInd, "app_indicator_new", app_indicator_new);
        indOk = indOk && loadSym(hInd, "app_indicator_set_status", app_indicator_set_status);
        indOk = indOk && loadSym(hInd, "app_indicator_set_menu", app_indicator_set_menu);
        indOk = indOk && loadSym(hInd, "app_indicator_set_icon_full", app_indicator_set_icon_full);
        indOk = indOk && loadSym(hInd, "app_indicator_set_icon_theme_path", app_indicator_set_icon_theme_path);
        indOk = indOk && loadSym(hInd, "app_indicator_set_title", app_indicator_set_title);
        g_appIndicatorLoaded = indOk;
    }

    return true;
}

gulong connectSignal(void* instance, const(char)* sigName, GCallback handler, gpointer data = null) nothrow {
    return g_signal_connect_data(instance, sigName, handler, data, null, 0);
}

void addCssClass(GtkWidget* w, const(char)* cls) nothrow {
    if (w is null) return;
    auto ctx = gtk_widget_get_style_context(w);
    if (ctx !is null) gtk_style_context_add_class(ctx, cls);
}

void removeCssClass(GtkWidget* w, const(char)* cls) nothrow {
    if (w is null) return;
    auto ctx = gtk_widget_get_style_context(w);
    if (ctx !is null) gtk_style_context_remove_class(ctx, cls);
}
