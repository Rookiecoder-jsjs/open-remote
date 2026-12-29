// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#include "desktop.h"
#include "linux_microphone_channel.h"
#include "linux_pointer_lock_policy.h"
#include "linux_viewer.h"

#ifdef GDK_WINDOWING_WAYLAND
#include <gdk/gdkwayland.h>
#endif

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <string>
#include <vector>

namespace {
struct RemoteCursorCache {
  struct Entry {
    std::vector<uint8_t> png;
    int scale = 1;
    int w = 0, h = 0, hx = 0, hy = 0;
    GdkCursor* cursor = nullptr;
  };
  std::vector<Entry> entries;
  GdkCursor* active = nullptr;

  ~RemoteCursorCache() { clear(); }
  void clear() {
    for (auto& e : entries) {
      if (e.cursor) g_object_unref(e.cursor);
    }
    entries.clear();
    active = nullptr;
  }

  GdkCursor* getOrCreate(GtkWidget* widget, const uint8_t* png, size_t len,
                         double logical_w, double logical_h, double hot_x, double hot_y) {
    if (!widget || !png || len == 0 || len > 16384) return nullptr;
    auto* win = gtk_widget_get_window(widget);
    if (!win) return nullptr;
    const int scale = std::max(1, gtk_widget_get_scale_factor(widget));
    const int kw = static_cast<int>(std::lround(logical_w * 10.0));
    const int kh = static_cast<int>(std::lround(logical_h * 10.0));
    const int khx = static_cast<int>(std::lround(hot_x * 1000.0));
    const int khy = static_cast<int>(std::lround(hot_y * 1000.0));
    for (size_t i = 0; i < entries.size(); ++i) {
      auto& e = entries[i];
      if (e.scale == scale && e.w == kw && e.h == kh && e.hx == khx && e.hy == khy &&
          e.png.size() == len && std::memcmp(e.png.data(), png, len) == 0) {
        Entry hit = std::move(e);
        entries.erase(entries.begin() + static_cast<ptrdiff_t>(i));
        entries.push_back(std::move(hit));
        return entries.back().cursor;
      }
    }
    g_autoptr(GdkPixbufLoader) loader = gdk_pixbuf_loader_new_with_type("png", nullptr);
    if (!loader || !gdk_pixbuf_loader_write(loader, png, len, nullptr) ||
        !gdk_pixbuf_loader_close(loader, nullptr)) {
      return nullptr;
    }
    GdkPixbuf* raw = gdk_pixbuf_loader_get_pixbuf(loader);
    if (!raw) return nullptr;
    const int src_w = gdk_pixbuf_get_width(raw);
    const int src_h = gdk_pixbuf_get_height(raw);
    if (src_w <= 0 || src_h <= 0) return nullptr;
    if (gdk_pixbuf_get_has_alpha(raw) && gdk_pixbuf_get_n_channels(raw) >= 4) {
      const guchar* px = gdk_pixbuf_read_pixels(raw);
      const int rowstride = gdk_pixbuf_get_rowstride(raw);
      const int ch = gdk_pixbuf_get_n_channels(raw);
      bool has_visible = false;
      for (int y = 0; y < src_h && !has_visible; ++y) {
        const guchar* row = px + y * rowstride;
        for (int x = 0; x < src_w; ++x) {
          if (row[x * ch + 3] != 0) {
            has_visible = true;
            break;
          }
        }
      }
      if (!has_visible) return nullptr;
    }
    const double base_w = (logical_w >= 8.0 && logical_w <= 96.0)
        ? logical_w
        : (src_w >= 48 ? static_cast<double>(src_w) / 2.0 : static_cast<double>(src_w));
    const double base_h = (logical_h >= 8.0 && logical_h <= 96.0)
        ? logical_h
        : (src_h >= 48 ? static_cast<double>(src_h) / 2.0 : static_cast<double>(src_h));
    const int px_w = std::clamp(static_cast<int>(std::lround(base_w * scale)), 12, 128);
    const int px_h = std::clamp(static_cast<int>(std::lround(base_h * scale)), 12, 128);
    g_autoptr(GdkPixbuf) scaled = (px_w == src_w && px_h == src_h)
        ? GDK_PIXBUF(g_object_ref(raw))
        : gdk_pixbuf_scale_simple(raw, px_w, px_h, GDK_INTERP_BILINEAR);
    if (!scaled) return nullptr;
    cairo_surface_t* surface = gdk_cairo_surface_create_from_pixbuf(scaled, scale, win);
    if (!surface) return nullptr;
    const double hx = std::clamp(hot_x * base_w, 0.0, std::max(0.0, base_w - 1.0));
    const double hy = std::clamp(hot_y * base_h, 0.0, std::max(0.0, base_h - 1.0));
    GdkCursor* cursor = gdk_cursor_new_from_surface(gdk_window_get_display(win), surface, hx, hy);
    cairo_surface_destroy(surface);
    if (!cursor) return nullptr;
    Entry entry;
    entry.png.assign(png, png + len);
    entry.scale = scale;
    entry.w = kw;
    entry.h = kh;
    entry.hx = khx;
    entry.hy = khy;
    entry.cursor = cursor;
    entries.push_back(std::move(entry));
    if (entries.size() > 32) {
      if (entries.front().cursor) g_object_unref(entries.front().cursor);
      entries.erase(entries.begin());
    }
    return cursor;
  }
};

struct Desktop {
  GtkWindow* window;
  FlTextureRegistrar* textures;
  std::string dir;
  GtkWidget* view_widget = nullptr;
  RemoteCursorCache cursors;
  GDBusConnection* bus = nullptr;
  guint registration = 0, watcher = 0, menu = 0, revision = 1;
  GSettings* preferences = nullptr;
  bool controlled = false, english = true;
  bool close_to_tray = false, quitting = false, hidden = false;
  FlMethodChannel* channel = nullptr;

  // A hidden window can only come back through a tray that is really shown.
  bool tray_visible() const {
    if (!registration) return false;
    g_autoptr(GVariant) reply = g_dbus_connection_call_sync(bus,
        "org.kde.StatusNotifierWatcher", "/StatusNotifierWatcher",
        "org.freedesktop.DBus.Properties", "Get",
        g_variant_new("(ss)", "org.kde.StatusNotifierWatcher", "IsStatusNotifierHostRegistered"),
        G_VARIANT_TYPE("(v)"), G_DBUS_CALL_FLAGS_NO_AUTO_START, 500, nullptr, nullptr);
    if (!reply) return false;
    g_autoptr(GVariant) value = nullptr;
    g_variant_get(reply, "(v)", &value);
    return g_variant_is_of_type(value, G_VARIANT_TYPE_BOOLEAN) && g_variant_get_boolean(value);
  }

  void quit() {
    quitting = true;
    gtk_window_close(window);
  }

  void menu_event(gint32 id, const gchar* event) {
    if (quitting || strcmp(event, "clicked")) return;
    if (id == 1) gtk_window_present(window);
    if (id == 2) quit();
  }

  void on_show() {
    if (!hidden) return;
    hidden = false;
#ifdef GDK_WINDOWING_WAYLAND
    if (!GDK_IS_WAYLAND_DISPLAY(gtk_widget_get_display(view_widget))) return;
    // GTK replaces the Wayland surface after a tray hide. On Flutter 3.50
    // an unchanged allocation can leave the new subsurface empty, even after
    // queue_draw. Invalidate the view metrics on the first mapped frame and
    // restore them before paint, without resizing the compositor's window.
    gtk_widget_add_tick_callback(view_widget, [](GtkWidget* view, GdkFrameClock*,
                                                 gpointer) -> gboolean {
      GtkAllocation allocation;
      gtk_widget_get_allocation(view, &allocation);
      if (allocation.width > 1 && gtk_widget_get_mapped(view)) {
        GtkAllocation temporary = allocation;
        --temporary.width;
        gtk_widget_size_allocate(view, &temporary);
        gtk_widget_size_allocate(view, &allocation);
      }
      return G_SOURCE_REMOVE;
    }, nullptr, nullptr);
#endif
  }

  const char* title() const {
    if (controlled) return english ? "This computer is being controlled" : "本机被控中";
    return english ? "Open Remote" : "开源远控";
  }

  void update() {
    gtk_window_set_title(window,title());
    if (menu) {
      g_dbus_connection_emit_signal(bus, nullptr, "/Menu", "com.canonical.dbusmenu",
        "LayoutUpdated", g_variant_new("(ui)", ++revision, 0), nullptr);
    }
    if (registration) {
      for (auto* signal : {"NewTitle", "NewToolTip"})
        g_dbus_connection_emit_signal(bus,nullptr,"/StatusNotifierItem",
          "org.kde.StatusNotifierItem",signal,nullptr,nullptr);
      g_dbus_connection_emit_signal(bus,nullptr,"/StatusNotifierItem",
        "org.kde.StatusNotifierItem","NewStatus",
        g_variant_new("(s)",controlled?"NeedsAttention":"Active"),nullptr);
    }
  }

  ~Desktop(){
    g_clear_object(&preferences);
    g_clear_object(&channel);
    if(menu)g_dbus_connection_unregister_object(bus,menu);
    if(watcher)g_bus_unwatch_name(watcher);
    if(registration)g_dbus_connection_unregister_object(bus,registration);
    g_clear_object(&bus);
  }
};

// Ubuntu's indicator host requires a Menu object even for an item that
// implements Activate. The first entry also exposes the live session state.
guint RegisterMenu(Desktop* d) {
  const char* xml = R"xml(<node><interface name="com.canonical.dbusmenu">
    <property name="Version" type="u" access="read"/>
    <property name="TextDirection" type="s" access="read"/>
    <property name="Status" type="s" access="read"/>
    <property name="IconThemePath" type="as" access="read"/>
    <method name="GetLayout">
      <arg type="i" direction="in"/><arg type="i" direction="in"/><arg type="as" direction="in"/>
      <arg type="u" direction="out"/><arg type="(ia{sv}av)" direction="out"/>
    </method>
    <method name="GetGroupProperties">
      <arg type="ai" direction="in"/><arg type="as" direction="in"/>
      <arg type="a(ia{sv})" direction="out"/>
    </method>
    <method name="AboutToShow"><arg type="i" direction="in"/><arg type="b" direction="out"/></method>
    <method name="AboutToShowGroup">
      <arg type="ai" direction="in"/>
      <arg type="ai" direction="out"/><arg type="ai" direction="out"/>
    </method>
    <method name="EventGroup">
      <arg type="a(isvu)" direction="in"/><arg type="ai" direction="out"/>
    </method>
    <method name="Event">
      <arg type="i" direction="in"/><arg type="s" direction="in"/>
      <arg type="v" direction="in"/><arg type="u" direction="in"/>
    </method>
    <signal name="LayoutUpdated"><arg type="u"/><arg type="i"/></signal>
  </interface></node>)xml";
  static const GDBusInterfaceVTable callbacks = {
    [](GDBusConnection*, const char*, const char*, const char*, const char* method,
       GVariant* args, GDBusMethodInvocation* invocation, gpointer user) {
      auto* app = static_cast<Desktop*>(user);
      auto props = [app](int id) {
        GVariantBuilder values;
        g_variant_builder_init(&values, G_VARIANT_TYPE_VARDICT);
        if (id == 0) {
          g_variant_builder_add(&values, "{sv}", "children-display", g_variant_new_string("submenu"));
        } else {
          g_variant_builder_add(&values, "{sv}", "label", g_variant_new_string(
              id == 1 ? app->title() : app->english ? "Quit" : "退出"));
        }
        return g_variant_builder_end(&values);
      };
      GVariant* result = nullptr;
      if (!strcmp(method, "GetLayout")) {
        GVariantBuilder children;
        g_variant_builder_init(&children, G_VARIANT_TYPE("av"));
        for (int i : {1, 2})
          g_variant_builder_add(&children, "v", g_variant_new("(i@a{sv}av)", i, props(i), nullptr));
        result = g_variant_new("(u(i@a{sv}av))", app->revision, 0, props(0), &children);
      } else if (!strcmp(method, "GetGroupProperties")) {
        GVariantBuilder rows;
        g_variant_builder_init(&rows, G_VARIANT_TYPE("a(ia{sv})"));
        for (int i : {0, 1, 2}) g_variant_builder_add(&rows, "(i@a{sv})", i, props(i));
        result = g_variant_new("(a(ia{sv}))", &rows);
      } else if (!strcmp(method, "AboutToShow")) {
        result = g_variant_new("(b)", FALSE);
      } else if (!strcmp(method, "Event")) {
        gint32 id;
        const gchar* event;
        g_variant_get_child(args, 0, "i", &id);
        g_variant_get_child(args, 1, "&s", &event);
        app->menu_event(id, event);
      } else {
        // libdbusmenu groups both menu opens and clicks for protocol v3.
        const bool clicks = !strcmp(method, "EventGroup");
        GVariantBuilder errors;
        g_variant_builder_init(&errors, G_VARIANT_TYPE("ai"));
        g_autoptr(GVariant) items = g_variant_get_child_value(args, 0);
        GVariantIter iter;
        g_variant_iter_init(&iter, items);
        gint32 id;
        const gchar* event = nullptr;
        while (clicks ? g_variant_iter_next(&iter, "(i&svu)", &id, &event, nullptr, nullptr)
                      : g_variant_iter_next(&iter, "i", &id)) {
          if (id < 0 || id > 2) {
            g_variant_builder_add(&errors, "i", id);
          } else if (clicks) {
            app->menu_event(id, event);
          }
        }
        // The fixed layout needs no refresh in AboutToShowGroup.
        result = clicks ? g_variant_new("(ai)", &errors)
                        : g_variant_new("(aiai)", nullptr, &errors);
      }
      g_dbus_method_invocation_return_value(invocation, result);
    },
    [](GDBusConnection*, const char*, const char*, const char*, const char* property,
       GError**, gpointer) -> GVariant* {
      if (!strcmp(property, "Version")) return g_variant_new_uint32(3);
      if (!strcmp(property, "TextDirection")) return g_variant_new_string("ltr");
      if (!strcmp(property, "IconThemePath")) return g_variant_new_strv(nullptr, 0);
      return g_variant_new_string("normal");
    }, nullptr, {nullptr}};
  g_autoptr(GDBusNodeInfo) node = g_dbus_node_info_new_for_xml(xml, nullptr);
  return g_dbus_connection_register_object(d->bus, "/Menu", node->interfaces[0],
                                            &callbacks, d, nullptr, nullptr);
}

// Register directly with the desktop shell, including after a shell restart.
void Tray(Desktop* d) {
  d->bus=g_bus_get_sync(G_BUS_TYPE_SESSION,nullptr,nullptr);
  if(!d->bus)return;
  const char* xml=R"xml(<node><interface name="org.kde.StatusNotifierItem">
    <property name="Category" type="s" access="read"/>
    <property name="Id" type="s" access="read"/>
    <property name="Title" type="s" access="read"/>
    <property name="Status" type="s" access="read"/>
    <property name="IconName" type="s" access="read"/>
    <property name="AttentionIconName" type="s" access="read"/>
    <property name="ToolTip" type="(sa(iiay)ss)" access="read"/>
    <property name="Menu" type="o" access="read"/>
    <property name="ItemIsMenu" type="b" access="read"/>
    <method name="Activate"><arg type="i" direction="in"/><arg type="i" direction="in"/></method>
    <signal name="NewTitle"/><signal name="NewToolTip"/>
    <signal name="NewStatus"><arg type="s"/></signal>
  </interface></node>)xml";
  static const GDBusInterfaceVTable callbacks={
    [](GDBusConnection*,const gchar*,const gchar*,const gchar*,const gchar*,GVariant*,
       GDBusMethodInvocation* request,gpointer data){
      gtk_window_present(static_cast<Desktop*>(data)->window);
      g_dbus_method_invocation_return_value(request,nullptr);
    },
    [](GDBusConnection*,const gchar*,const gchar*,const gchar*,const gchar* name,GError**,gpointer data)->GVariant*{
      auto* d=static_cast<Desktop*>(data);
      if(!strcmp(name,"Category"))return g_variant_new_string("ApplicationStatus");
      if(!strcmp(name,"Id"))return g_variant_new_string("OpenRemote");
      if(!strcmp(name,"Title"))return g_variant_new_string(d->title());
      if(!strcmp(name,"Status"))return g_variant_new_string(d->controlled?"NeedsAttention":"Active");
      if(!strcmp(name,"Menu"))return g_variant_new_object_path("/Menu");
      if(!strcmp(name,"ItemIsMenu"))return g_variant_new_boolean(false);
      if(!strcmp(name,"ToolTip"))return g_variant_new("(sa(iiay)ss)","",nullptr,d->title(),"Open Remote");
      if(!strcmp(name,"AttentionIconName"))return g_variant_new_string("video-display");
      return g_variant_new_string((d->dir+"/data/openremote.png").c_str());
    },nullptr,{nullptr}};
  g_autoptr(GDBusNodeInfo) info=g_dbus_node_info_new_for_xml(xml,nullptr);
  d->menu=RegisterMenu(d);
  d->registration=g_dbus_connection_register_object(d->bus,"/StatusNotifierItem",
      info->interfaces[0],&callbacks,d,nullptr,nullptr);
  if(d->registration)d->watcher=g_bus_watch_name_on_connection(d->bus,"org.kde.StatusNotifierWatcher",
      G_BUS_NAME_WATCHER_FLAGS_NONE,[](GDBusConnection* bus,const char* name,const char*,gpointer){
        g_dbus_connection_call(bus,name,"/StatusNotifierWatcher","org.kde.StatusNotifierWatcher",
          "RegisterStatusNotifierItem",g_variant_new("(s)","/StatusNotifierItem"),
          nullptr,G_DBUS_CALL_FLAGS_NONE,-1,nullptr,nullptr,nullptr);
      },[](GDBusConnection*,const char*,gpointer data){
        // The tray went away: do not leave the window unreachable.
        auto* d=static_cast<Desktop*>(data);
        if(d->hidden)gtk_window_present(d->window);
      },d,nullptr);
}

// Coordinates GDK seat grabs between keyboard shortcut forwarding (SessionKeys)
// and relative mouse capture (SessionPointerLock) so neither cancels the other.
struct SessionPointerLock;

struct SessionKeys {
  GtkWindow* window;
  bool wanted = false;
  GdkSeat* seat = nullptr;
  SessionPointerLock* pointer_lock = nullptr;
  void release();
  bool acquire();
  ~SessionKeys();
};

struct SessionPointerLock {
  GtkWindow* main_window;
  FlMethodChannel* channel;
  SessionKeys* keys = nullptr;
  openremote_linux::LinuxPointerLockPolicy policy{8};
  GtkWindow* locked_window = nullptr;
  GdkSeat* seat = nullptr;
  GdkCursor* blank_cursor = nullptr;
  bool has_view_id = false;
  int64_t view_id = 0;
  bool has_rect = false;
  double rect_l = 0, rect_t = 0, rect_w = 0, rect_h = 0;
  gulong motion_sig = 0;
  gulong button_press_sig = 0;
  gulong button_release_sig = 0;
  gulong scroll_sig = 0;
  gulong active_sig = 0;
  gulong state_sig = 0;
  gulong grab_broken_sig = 0;
  gulong configure_sig = 0;
  gulong destroy_sig = 0;
  guint flush_timer = 0;

  static int64_t NowMs() { return g_get_monotonic_time() / 1000; }

  static bool ReadDouble(FlValue* map, const char* key, double* out) {
    if (!map || fl_value_get_type(map) != FL_VALUE_TYPE_MAP) return false;
    FlValue* v = fl_value_lookup_string(map, key);
    if (!v) return false;
    if (fl_value_get_type(v) == FL_VALUE_TYPE_FLOAT) {
      *out = fl_value_get_float(v);
      return true;
    }
    if (fl_value_get_type(v) == FL_VALUE_TYPE_INT) {
      *out = static_cast<double>(fl_value_get_int(v));
      return true;
    }
    return false;
  }

  static bool ReadInt64(FlValue* map, const char* key, int64_t* out) {
    if (!map || fl_value_get_type(map) != FL_VALUE_TYPE_MAP) return false;
    FlValue* v = fl_value_lookup_string(map, key);
    if (!v || fl_value_get_type(v) != FL_VALUE_TYPE_INT) return false;
    *out = fl_value_get_int(v);
    return true;
  }

  void ParseRect(FlValue* args) {
    double l = 0, t = 0, w = 0, h = 0;
    if (ReadDouble(args, "left", &l) && ReadDouble(args, "top", &t) &&
        ReadDouble(args, "width", &w) && ReadDouble(args, "height", &h) &&
        w > 1.0 && h > 1.0) {
      has_rect = true;
      rect_l = l;
      rect_t = t;
      rect_w = w;
      rect_h = h;
    } else {
      has_rect = false;
    }
  }

  GtkWindow* ResolveWindow(bool with_view, int64_t target_view_id) const {
    if (!with_view || target_view_id == 0) return main_window;
    GtkWindow* found = nullptr;
    GList* toplevels = gtk_window_list_toplevels();
    for (GList* it = toplevels; it; it = it->next) {
      auto* win = GTK_WINDOW(it->data);
      const gint vid = GPOINTER_TO_INT(g_object_get_data(G_OBJECT(win), "openremote-view-id"));
      if (vid != 0 && static_cast<int64_t>(vid) == target_view_id) {
        found = win;
        break;
      }
    }
    g_list_free(toplevels);
    return found ? found : main_window;
  }

  void WarpToAnchor() {
    if (!locked_window) return;
    GdkWindow* gwin = gtk_widget_get_window(GTK_WIDGET(locked_window));
    if (!gwin) return;
    int wx = 0, wy = 0;
    gdk_window_get_origin(gwin, &wx, &wy);
    const int ww = gdk_window_get_width(gwin);
    const int wh = gdk_window_get_height(gwin);
    const auto [ax, ay] = openremote_linux::LinuxPointerLockPolicy::ComputeAnchor(
        wx, wy, ww, wh, has_rect, rect_l, rect_t, rect_w, rect_h);
    policy.UpdateAnchor(ax, ay);
    GdkSeat* s = seat ? seat : gdk_display_get_default_seat(gdk_window_get_display(gwin));
    if (GdkDevice* ptr = s ? gdk_seat_get_pointer(s) : nullptr) {
      gdk_device_warp(ptr, gdk_window_get_screen(gwin),
                      static_cast<gint>(std::lround(ax)),
                      static_cast<gint>(std::lround(ay)));
    }
  }

  void CancelFlushTimer() {
    if (flush_timer) {
      g_source_remove(flush_timer);
      flush_timer = 0;
    }
  }

  void EmitDelta(double dx, double dy) {
    if (!channel || (dx == 0.0 && dy == 0.0)) return;
    g_autoptr(FlValue) map = fl_value_new_map();
    fl_value_set_string_take(map, "kind", fl_value_new_string("delta"));
    fl_value_set_string_take(map, "dx", fl_value_new_float(dx));
    fl_value_set_string_take(map, "dy", fl_value_new_float(dy));
    if (has_view_id) fl_value_set_string_take(map, "viewId", fl_value_new_int(view_id));
    fl_method_channel_invoke_method(channel, "event", map, nullptr, nullptr, nullptr);
  }

  void FlushPending() {
    CancelFlushTimer();
    if (const auto delta = policy.Flush(NowMs())) {
      EmitDelta(delta->first, delta->second);
    }
  }

  void DisconnectSignals() {
    if (!locked_window) return;
    auto disc = [&](gulong& id) {
      if (id && g_signal_handler_is_connected(locked_window, id)) {
        g_signal_handler_disconnect(locked_window, id);
      }
      id = 0;
    };
    disc(motion_sig);
    disc(button_press_sig);
    disc(button_release_sig);
    disc(scroll_sig);
    disc(active_sig);
    disc(state_sig);
    disc(grab_broken_sig);
    disc(configure_sig);
    disc(destroy_sig);
  }

  bool Lock(FlValue* args) {
    int64_t vid = 0;
    const bool with_vid = ReadInt64(args, "viewId", &vid);
    GtkWindow* win = ResolveWindow(with_vid, vid);
    if (!win || !gtk_widget_get_visible(GTK_WIDGET(win)) || !gtk_window_is_active(win)) {
      return false;
    }
    GdkWindow* gwin = gtk_widget_get_window(GTK_WIDGET(win));
    if (!gwin || (gdk_window_get_state(gwin) & GDK_WINDOW_STATE_ICONIFIED) != 0) {
      return false;
    }

    if (policy.locked) {
      if (locked_window != win) {
        Unlock("focus_lost", /*notify_dart=*/true);
      } else {
        has_view_id = with_vid;
        view_id = vid;
        ParseRect(args);
        WarpToAnchor();
        return true;
      }
    }

    has_view_id = with_vid;
    view_id = vid;
    ParseRect(args);

    GdkDisplay* display = gdk_window_get_display(gwin);
    GdkSeat* candidate = gdk_display_get_default_seat(display);
    if (!candidate) return false;

    if (keys && keys->seat) {
      gdk_seat_ungrab(keys->seat);
      keys->seat = nullptr;
    }

    GdkCursor* cursor = gdk_cursor_new_for_display(display, GDK_BLANK_CURSOR);
    GdkSeatCapabilities caps = GDK_SEAT_CAPABILITY_POINTER;
    const bool keep_keys = keys && keys->wanted && win == keys->window && gtk_window_is_active(keys->window);
    if (keep_keys) {
      caps = static_cast<GdkSeatCapabilities>(caps | GDK_SEAT_CAPABILITY_KEYBOARD);
    }
    if (gdk_seat_grab(candidate, gwin, caps, TRUE, cursor, nullptr, nullptr, nullptr) != GDK_GRAB_SUCCESS) {
      if (cursor) g_object_unref(cursor);
      if (keep_keys && keys) keys->acquire();
      return false;
    }

    seat = candidate;
    blank_cursor = cursor;
    locked_window = win;
    if (keep_keys && keys) keys->seat = candidate;

    int wx = 0, wy = 0;
    gdk_window_get_origin(gwin, &wx, &wy);
    const auto [ax, ay] = openremote_linux::LinuxPointerLockPolicy::ComputeAnchor(
        wx, wy, gdk_window_get_width(gwin), gdk_window_get_height(gwin),
        has_rect, rect_l, rect_t, rect_w, rect_h);
    policy.BeginLock(ax, ay);
    if (GdkDevice* ptr = gdk_seat_get_pointer(seat)) {
      gdk_device_warp(ptr, gdk_window_get_screen(gwin),
                      static_cast<gint>(std::lround(ax)),
                      static_cast<gint>(std::lround(ay)));
    }

    gtk_widget_add_events(GTK_WIDGET(win),
                          GDK_POINTER_MOTION_MASK | GDK_BUTTON_PRESS_MASK |
                              GDK_BUTTON_RELEASE_MASK | GDK_SCROLL_MASK);

    motion_sig = g_signal_connect(
        win, "motion-notify-event",
        G_CALLBACK(+[](GtkWidget* w, GdkEventMotion* e, gpointer data) -> gboolean {
          auto* self = static_cast<SessionPointerLock*>(data);
          if (!self->policy.locked) return FALSE;
          if (!gtk_window_is_active(GTK_WINDOW(w))) {
            self->Unlock("focus_lost", /*notify_dart=*/true);
            return FALSE;
          }
          const auto outcome = self->policy.OnMotion(e->x_root, e->y_root, NowMs());
          if (outcome.recenter && self->seat) {
            if (GdkWindow* gw = gtk_widget_get_window(w)) {
              if (GdkDevice* ptr = gdk_seat_get_pointer(self->seat)) {
                gdk_device_warp(ptr, gdk_window_get_screen(gw),
                                static_cast<gint>(std::lround(self->policy.anchor_x)),
                                static_cast<gint>(std::lround(self->policy.anchor_y)));
              }
            }
          }
          if (outcome.emit) {
            self->CancelFlushTimer();
            self->EmitDelta(outcome.emit->first, outcome.emit->second);
          } else if (outcome.schedule_flush && !self->flush_timer) {
            self->flush_timer = g_timeout_add(
                static_cast<guint>(self->policy.coalesce_interval_ms),
                [](gpointer p) -> gboolean {
                  auto* lock = static_cast<SessionPointerLock*>(p);
                  lock->flush_timer = 0;
                  lock->FlushPending();
                  return FALSE;
                },
                self);
          }
          const bool any_button = (e->state & (GDK_BUTTON1_MASK | GDK_BUTTON2_MASK | GDK_BUTTON3_MASK)) != 0;
          return any_button ? FALSE : TRUE;
        }),
        this);

    auto flush_cb = G_CALLBACK(+[](GtkWidget*, GdkEvent*, gpointer data) -> gboolean {
      auto* self = static_cast<SessionPointerLock*>(data);
      if (self->policy.locked) self->FlushPending();
      return FALSE;
    });
    button_press_sig = g_signal_connect(win, "button-press-event", flush_cb, this);
    button_release_sig = g_signal_connect(win, "button-release-event", flush_cb, this);
    scroll_sig = g_signal_connect(win, "scroll-event", flush_cb, this);

    active_sig = g_signal_connect(
        win, "notify::is-active",
        G_CALLBACK(+[](GtkWindow* w, GParamSpec*, gpointer data) {
          auto* self = static_cast<SessionPointerLock*>(data);
          if (!gtk_window_is_active(w)) self->Unlock("focus_lost", /*notify_dart=*/true);
        }),
        this);
    state_sig = g_signal_connect(
        win, "window-state-event",
        G_CALLBACK(+[](GtkWidget*, GdkEventWindowState* e, gpointer data) -> gboolean {
          auto* self = static_cast<SessionPointerLock*>(data);
          if ((e->new_window_state & GDK_WINDOW_STATE_ICONIFIED) != 0) {
            self->Unlock("minimized", /*notify_dart=*/true);
          } else if (self->policy.locked) {
            self->WarpToAnchor();
          }
          return FALSE;
        }),
        this);
    grab_broken_sig = g_signal_connect(
        win, "grab-broken-event",
        G_CALLBACK(+[](GtkWidget*, GdkEventGrabBroken*, gpointer data) -> gboolean {
          static_cast<SessionPointerLock*>(data)->Unlock("focus_lost", /*notify_dart=*/true);
          return FALSE;
        }),
        this);
    configure_sig = g_signal_connect(
        win, "configure-event",
        G_CALLBACK(+[](GtkWidget*, GdkEvent*, gpointer data) -> gboolean {
          auto* self = static_cast<SessionPointerLock*>(data);
          if (self->policy.locked) self->WarpToAnchor();
          return FALSE;
        }),
        this);
    destroy_sig = g_signal_connect(
        win, "destroy",
        G_CALLBACK(+[](GtkWidget*, gpointer data) {
          auto* self = static_cast<SessionPointerLock*>(data);
          self->locked_window = nullptr;
          self->Unlock("closed", /*notify_dart=*/true);
        }),
        this);

    return true;
  }

  void Unlock(const char* reason, bool notify_dart) {
    CancelFlushTimer();
    DisconnectSignals();
    const bool was_locked = policy.locked;
    const bool prev_has_vid = has_view_id;
    const int64_t prev_vid = view_id;
    policy.EndLock();
    locked_window = nullptr;
    has_view_id = false;
    view_id = 0;

    if (seat) {
      GdkSeat* old_seat = seat;
      seat = nullptr;
      if (keys && keys->seat == old_seat) keys->seat = nullptr;
      gdk_seat_ungrab(old_seat);
    }
    if (blank_cursor) {
      g_object_unref(blank_cursor);
      blank_cursor = nullptr;
    }
    if (keys && keys->wanted && !gtk_widget_in_destruction(GTK_WIDGET(keys->window)) &&
        gtk_window_is_active(keys->window)) {
      keys->acquire();
    }
    if (was_locked && notify_dart && channel) {
      g_autoptr(FlValue) map = fl_value_new_map();
      fl_value_set_string_take(map, "kind", fl_value_new_string("state"));
      fl_value_set_string_take(map, "locked", fl_value_new_bool(false));
      fl_value_set_string_take(map, "reason", fl_value_new_string(reason));
      if (prev_has_vid) fl_value_set_string_take(map, "viewId", fl_value_new_int(prev_vid));
      fl_method_channel_invoke_method(channel, "event", map, nullptr, nullptr, nullptr);
    }
  }

  ~SessionPointerLock() {
    if (keys && keys->pointer_lock == this) keys->pointer_lock = nullptr;
    Unlock("closed", /*notify_dart=*/false);
    g_clear_object(&channel);
  }
};

void SessionKeys::release() {
  if (pointer_lock && pointer_lock->policy.locked && pointer_lock->locked_window == window) {
    seat = nullptr;
    return;
  }
  if (seat) gdk_seat_ungrab(seat);
  seat = nullptr;
}

bool SessionKeys::acquire() {
  if (!wanted || !gtk_window_is_active(window)) return false;
  if (pointer_lock && pointer_lock->policy.locked && pointer_lock->locked_window == window) {
    // Re-grab with combined pointer + keyboard capabilities so pointer lock stays intact.
    GdkWindow* gwin = gtk_widget_get_window(GTK_WIDGET(window));
    auto* candidate = gdk_display_get_default_seat(gtk_widget_get_display(GTK_WIDGET(window)));
    if (candidate && gwin &&
        gdk_seat_grab(candidate, gwin,
                      static_cast<GdkSeatCapabilities>(GDK_SEAT_CAPABILITY_POINTER | GDK_SEAT_CAPABILITY_KEYBOARD),
                      TRUE, pointer_lock->blank_cursor, nullptr, nullptr, nullptr) == GDK_GRAB_SUCCESS) {
      pointer_lock->seat = candidate;
      seat = candidate;
      return true;
    }
    return false;
  }
  if (seat) return true;
  auto* widget = GTK_WIDGET(window);
  auto* candidate = gdk_display_get_default_seat(gtk_widget_get_display(widget));
  if (gdk_seat_grab(candidate, gtk_widget_get_window(widget), GDK_SEAT_CAPABILITY_KEYBOARD,
                    TRUE, nullptr, nullptr, nullptr, nullptr) != GDK_GRAB_SUCCESS) return false;
  seat = candidate;
  return true;
}

SessionKeys::~SessionKeys() {
  if (pointer_lock && pointer_lock->keys == this) pointer_lock->keys = nullptr;
  release();
}

void PointerLockCall(FlMethodChannel*, FlMethodCall* call, gpointer data) {
  auto* lock = static_cast<SessionPointerLock*>(data);
  const char* name = fl_method_call_get_name(call);
  FlValue* args = fl_method_call_get_args(call);
  if (!strcmp(name, "lock")) {
    g_autoptr(FlValue) reply = fl_value_new_bool(lock->Lock(args));
    fl_method_call_respond_success(call, reply, nullptr);
  } else if (!strcmp(name, "updateRect")) {
    if (lock->policy.locked) {
      lock->ParseRect(args);
      lock->WarpToAnchor();
    }
    fl_method_call_respond_success(call, nullptr, nullptr);
  } else if (!strcmp(name, "unlock")) {
    lock->Unlock("manual", /*notify_dart=*/false);
    fl_method_call_respond_success(call, nullptr, nullptr);
  } else {
    fl_method_call_respond_not_implemented(call, nullptr);
  }
}

void Keyboard(FlMethodChannel*, FlMethodCall* call, gpointer data) {
  auto* keys = static_cast<SessionKeys*>(data);
  keys->release();
  keys->wanted = false;
  if (!strcmp(fl_method_call_get_name(call), "start")) {
    // Keep wanted=true even if the window is not yet active so notify::is-active
    // acquires the keyboard grab as soon as focus lands.
    keys->wanted = true;
    const bool active = gtk_window_is_active(keys->window);
    const bool ok = active ? keys->acquire() : true;
    if (active && !ok) keys->wanted = false;
    g_autoptr(FlValue) result = fl_value_new_string(ok ? "ok" : "unsupported");
    fl_method_call_respond_success(call, result, nullptr);
  } else fl_method_call_respond_success(call, nullptr, nullptr);
}

void Dispatch(FlMethodChannel*,FlMethodCall* call,gpointer data) {
  auto* d=static_cast<Desktop*>(data);
  if(HandleMedia(d->textures,call))return;
  auto* window=d->window;
  auto* args=fl_method_call_get_args(call);
  std::string m=fl_method_call_get_name(call);
  auto arg=[&](const char* key){return fl_value_lookup_string(args,key);};
  g_autoptr(FlValue) reply=nullptr;
  if(m=="helperInfo" || m=="info"){
    reply=fl_value_new_map();
    fl_value_set_string_take(reply,"path",fl_value_new_string((d->dir+"/open-remote").c_str()));
    fl_value_set_string_take(reply,"os",fl_value_new_string("linux"));
  }else if(m=="enableImmersiveTitleBar"){
    reply=fl_value_new_bool(true);
  }else if(m=="buttonLayout"){
    if(d->preferences) {
      g_autofree char* layout=g_settings_get_string(d->preferences,"button-layout");
      reply=fl_value_new_string(layout);
    } else reply=fl_value_new_string(":minimize,maximize,close");
  }else if(m=="isMaximized"){
    reply=fl_value_new_bool(gtk_window_is_maximized(window));
  }else if(m=="startDrag"){
    auto* widget=GTK_WIDGET(window);
    auto* pointer=gdk_seat_get_pointer(gdk_display_get_default_seat(gtk_widget_get_display(widget)));
    gint x=0, y=0;
    gdk_device_get_position(pointer,nullptr,&x,&y);
    gdk_window_begin_move_drag_for_device(gtk_widget_get_window(widget),pointer,1,x,y,GDK_CURRENT_TIME);
  }else if(m=="controlled"){
    d->controlled=fl_value_get_bool(args);
    d->update();
  }else if(m=="setLanguage"){
    d->english=!strcmp(fl_value_get_string(args),"en");
    d->update();
  }else if(m=="setCloseAction"){
    d->close_to_tray=!strcmp(fl_value_get_string(args),"tray");
  }else if(m=="showTrayHint"){
    if(d->bus){
      GVariantBuilder actions, hints;
      g_variant_builder_init(&actions,G_VARIANT_TYPE("as"));
      g_variant_builder_init(&hints,G_VARIANT_TYPE_VARDICT);
      g_dbus_connection_call(d->bus,"org.freedesktop.Notifications","/org/freedesktop/Notifications",
        "org.freedesktop.Notifications","Notify",
        g_variant_new("(susssasa{sv}i)",d->title(),0u,(d->dir+"/data/openremote.png").c_str(),
          fl_value_get_string(arg("title")),fl_value_get_string(arg("body")),&actions,&hints,-1),
        nullptr,G_DBUS_CALL_FLAGS_NONE,-1,nullptr,nullptr,nullptr);
    }
  }else if(m=="setWindowTitle"){
    if(!d->controlled)gtk_window_set_title(window,fl_value_get_string(args));
  }else if(m=="configureWindow"){
    if(auto* t=arg("title"))gtk_window_set_title(window,fl_value_get_string(t));
    if(auto* r=arg("resizable"))gtk_window_set_resizable(window,fl_value_get_bool(r));
    if(auto* mw=arg("minWidth"),*mh=arg("minHeight");mw&&mh)
      gtk_widget_set_size_request(GTK_WIDGET(window),fl_value_get_float(mw),fl_value_get_float(mh));
    if(auto* w=arg("width"),*h=arg("height");w&&h)
      gtk_window_resize(window,fl_value_get_float(w),fl_value_get_float(h));
  }else if(m=="minimize")gtk_window_iconify(window);
  else if(m=="showWindow")gtk_window_present(window);
  else if(m=="toggleMaximize"){
    if(gtk_window_is_maximized(window))gtk_window_unmaximize(window);else gtk_window_maximize(window);
  }else if(m=="monitorCount"){
    reply=fl_value_new_int(gdk_display_get_n_monitors(gtk_widget_get_display(GTK_WIDGET(window))));
  }else if(m=="isFullScreen"||m=="toggleFullScreen"){
    bool full=gdk_window_get_state(gtk_widget_get_window(GTK_WIDGET(window)))&GDK_WINDOW_STATE_FULLSCREEN;
    if(m=="isFullScreen")reply=fl_value_new_bool(full);
    else if(full)gtk_window_unfullscreen(window);else gtk_window_fullscreen(window);
  }else if(m=="close"){
    fl_method_call_respond_success(call,nullptr,nullptr);
    gtk_window_close(window);
    return;
  }else if(m=="pickDirectory"){
    auto* chooser=gtk_file_chooser_native_new(arg("title")?fl_value_get_string(arg("title")):nullptr,
        window,GTK_FILE_CHOOSER_ACTION_SELECT_FOLDER,nullptr,nullptr);
    if(arg("initial"))gtk_file_chooser_set_current_folder(GTK_FILE_CHOOSER(chooser),fl_value_get_string(arg("initial")));
    if(gtk_native_dialog_run(GTK_NATIVE_DIALOG(chooser))==GTK_RESPONSE_ACCEPT){
      g_autofree char* path=gtk_file_chooser_get_filename(GTK_FILE_CHOOSER(chooser));
      if(path)reply=fl_value_new_string(path);
    }
    g_object_unref(chooser);
  }else if(m=="setRemoteCursor"){
    if(auto* bytes_v=arg("bytes"); bytes_v && fl_value_get_type(bytes_v)==FL_VALUE_TYPE_UINT8_LIST){
      auto num=[&](const char* k){
        auto* v=arg(k);
        if(!v)return 0.0;
        if(fl_value_get_type(v)==FL_VALUE_TYPE_FLOAT)return fl_value_get_float(v);
        if(fl_value_get_type(v)==FL_VALUE_TYPE_INT)return static_cast<double>(fl_value_get_int(v));
        return 0.0;
      };
      GtkWidget* target=d->view_widget?d->view_widget:GTK_WIDGET(window);
      GdkCursor* c=d->cursors.getOrCreate(
          target, fl_value_get_uint8_list(bytes_v), fl_value_get_length(bytes_v),
          num("logicalWidth"), num("logicalHeight"), num("hotX"), num("hotY"));
      if(c){
        d->cursors.active=c;
        if(auto* gwin=gtk_widget_get_window(target)) gdk_window_set_cursor(gwin,c);
      } else if (d->cursors.active) {
        d->cursors.active=nullptr;
        if(auto* gwin=gtk_widget_get_window(target)) gdk_window_set_cursor(gwin,nullptr);
      }
    }
  }else if(m=="resetRemoteCursor"){
    d->cursors.active=nullptr;
    GtkWidget* target=d->view_widget?d->view_widget:GTK_WIDGET(window);
    if(auto* gwin=gtk_widget_get_window(target)) gdk_window_set_cursor(gwin,nullptr);
  }else if(m=="listInstalledApps"){
    reply=fl_value_new_list();
    GtkIconTheme* theme=gtk_icon_theme_get_default();
    g_autolist(GAppInfo) apps=g_app_info_get_all();
    int added=0;
    for(GList* l=apps; l && added<120; l=l->next){
      auto* info=G_APP_INFO(l->data);
      if(!g_app_info_should_show(info)) continue;
      const char* id=g_app_info_get_id(info);
      const char* name=g_app_info_get_display_name(info);
      if(!id || !*id || !name || !*name) continue;
      g_autoptr(FlValue) item=fl_value_new_map();
      fl_value_set_string_take(item,"id",fl_value_new_string(id));
      fl_value_set_string_take(item,"name",fl_value_new_string(name));
      if(GIcon* icon=g_app_info_get_icon(info); icon && theme){
        g_autoptr(GtkIconInfo) icon_info=gtk_icon_theme_lookup_by_gicon(theme,icon,32,GTK_ICON_LOOKUP_FORCE_SIZE);
        if(icon_info){
          g_autoptr(GdkPixbuf) pix=gtk_icon_info_load_icon(icon_info,nullptr);
          if(pix){
            gchar* buf=nullptr;
            gsize buf_len=0;
            if(gdk_pixbuf_save_to_buffer(pix,&buf,&buf_len,"png",nullptr,nullptr) && buf && buf_len<=8192){
              g_autofree gchar* b64=g_base64_encode(reinterpret_cast<const guchar*>(buf),buf_len);
              if(b64) fl_value_set_string_take(item,"icon",fl_value_new_string(b64));
            }
            g_free(buf);
          }
        }
      }
      fl_value_append(reply,item);
      ++added;
    }
  }else if(m=="revealInFileManager"){
    auto* pv=arg("path");
    const char* path=pv?fl_value_get_string(pv):nullptr;
    if(!path||!*path){
      reply=fl_value_new_bool(false);
    }else{
      g_autofree char* parent=g_path_get_dirname(path);
      g_autofree char* uri=g_filename_to_uri(g_file_test(path,G_FILE_TEST_IS_DIR)?path:parent,nullptr,nullptr);
      reply=fl_value_new_bool(uri && gtk_show_uri_on_window(window,uri,GDK_CURRENT_TIME,nullptr));
    }
  }else{
    fl_method_call_respond_not_implemented(call,nullptr);
    return;
  }
  fl_method_call_respond_success(call,reply,nullptr);
}
}  // namespace

void AttachDesktop(GtkWindow* window,FlView* view,bool primary){
  g_autofree char* exe=g_file_read_link("/proc/self/exe",nullptr);
  g_autofree char* dir=exe?g_path_get_dirname(exe):g_get_current_dir();
  auto* engine=fl_view_get_engine(view);
  auto* d=new Desktop{window,fl_engine_get_texture_registrar(engine),dir,GTK_WIDGET(view)};
  gtk_window_set_icon_from_file(window,(d->dir+"/data/openremote.png").c_str(),nullptr);
  if(primary)Tray(d);
  AttachDetached(window,view);
  AttachLinuxMicrophone(fl_engine_get_binary_messenger(engine));
  g_autoptr(FlStandardMethodCodec) codec=fl_standard_method_codec_new();
  {
    auto* keys = new SessionKeys{window};
    g_autoptr(FlMethodChannel) pointer_lock_ch = fl_method_channel_new(
        fl_engine_get_binary_messenger(engine),
        "openremote_native/pointer_lock", FL_METHOD_CODEC(codec));
    auto* pointer_lock = new SessionPointerLock{
        window, FL_METHOD_CHANNEL(g_object_ref(pointer_lock_ch)), keys};
    keys->pointer_lock = pointer_lock;
    g_object_set_data_full(G_OBJECT(window), "session-keys", keys,
      [](gpointer p) { delete static_cast<SessionKeys*>(p); });
    g_object_set_data_full(G_OBJECT(window), "session-pointer-lock", pointer_lock,
      [](gpointer p) { delete static_cast<SessionPointerLock*>(p); });
    g_signal_connect(window, "notify::is-active", G_CALLBACK(+[](GtkWindow* w, GParamSpec*, gpointer data) {
      auto* keys = static_cast<SessionKeys*>(data);
      if (gtk_window_is_active(w)) keys->acquire(); else keys->release();
    }), keys);
    g_autoptr(FlMethodChannel) keyboard=fl_method_channel_new(fl_engine_get_binary_messenger(engine),
        "openremote_native/keyboard",FL_METHOD_CODEC(codec));
    fl_method_channel_set_method_call_handler(keyboard,Keyboard,keys,nullptr);
    fl_method_channel_set_method_call_handler(pointer_lock_ch, PointerLockCall, pointer_lock, nullptr);
  }
  g_autoptr(FlMethodChannel) channel=fl_method_channel_new(fl_engine_get_binary_messenger(engine),
      "openremote_native",FL_METHOD_CODEC(codec));
  g_signal_connect_object(window, "window-state-event", G_CALLBACK(+[](
      GtkWidget*, GdkEventWindowState* event, gpointer data) -> gboolean {
    auto* ch = FL_METHOD_CHANNEL(data);
    g_autoptr(FlValue) zoom = fl_value_new_bool((event->new_window_state & GDK_WINDOW_STATE_MAXIMIZED) != 0);
    g_autoptr(FlValue) full = fl_value_new_bool((event->new_window_state & GDK_WINDOW_STATE_FULLSCREEN) != 0);
    fl_method_channel_invoke_method(ch, "maximized", zoom, nullptr, nullptr, nullptr);
    fl_method_channel_invoke_method(ch, "fullScreen", full, nullptr, nullptr, nullptr);
    return FALSE;
  }), channel, G_CONNECT_DEFAULT);
  if(primary){
    d->channel=FL_METHOD_CHANNEL(g_object_ref(channel));
    // "event" runs before every "delete-event" handler, so the engine's own
    // one cannot end the app first.
    g_signal_connect(window,"event",G_CALLBACK(+[](GtkWidget* w,GdkEvent* event,gpointer data)->gboolean{
      auto* d=static_cast<Desktop*>(data);
      if(event->type!=GDK_DELETE||d->quitting||!d->close_to_tray||!d->tray_visible())return FALSE;
      d->hidden=true;
      gtk_widget_hide(w);
      g_autoptr(FlValue) action=fl_value_new_string("hidden");
      fl_method_channel_invoke_method(d->channel,"trayAction",action,nullptr,nullptr,nullptr);
      return TRUE;
    }),d);
    g_signal_connect(window,"show",G_CALLBACK(+[](GtkWidget*,gpointer data){
      static_cast<Desktop*>(data)->on_show();
    }),d);
  }
  auto* source = g_settings_schema_source_get_default();
  g_autoptr(GSettingsSchema) schema = source ? g_settings_schema_source_lookup(
      source, "org.gnome.desktop.wm.preferences", TRUE) : nullptr;
  if (schema && g_settings_schema_has_key(schema, "button-layout")) {
    d->preferences = g_settings_new_full(schema, nullptr, nullptr);
    g_signal_connect_object(d->preferences, "changed::button-layout", G_CALLBACK(+[](
        GSettings* settings, gchar*, gpointer data) {
      g_autofree char* value = g_settings_get_string(settings, "button-layout");
      g_autoptr(FlValue) layout = fl_value_new_string(value);
      fl_method_channel_invoke_method(FL_METHOD_CHANNEL(data), "buttonLayout", layout, nullptr, nullptr, nullptr);
    }), channel, G_CONNECT_DEFAULT);
  }
  fl_method_channel_set_method_call_handler(channel,Dispatch,d,[](gpointer data){delete static_cast<Desktop*>(data);});
}
