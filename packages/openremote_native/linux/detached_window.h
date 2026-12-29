// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

// Secondary FlViews share the session engine and its registered video textures.
#pragma once
#include <map>
#include <memory>
#include <string>
#include <algorithm>
#include <cmath>

namespace {
struct Detached {
  GtkWindow* parent;
  FlMethodChannel* channel;
  RemoteTexture* texture;
  GtkWidget* window;
  FlMethodChannel* bridge = nullptr;
  bool app = false;
  gint64 slot = 0;
  std::string position;
  gint64 id;
  guint timer = 0;
  bool full = false, moving = false;
  guint drag = 0;
  void WatchDrag(){
    if(app || drag) return;
    drag=g_timeout_add(40,[](gpointer payload)->gboolean{
      auto& d=*static_cast<Detached*>(payload);
      auto* surface=gtk_widget_get_window(GTK_WIDGET(d.parent));
      if(!surface) { d.drag=0; return FALSE; }
      auto* seat=gdk_display_get_default_seat(gdk_window_get_display(surface));
      GdkModifierType flags{};
      int px,py;
      gdk_window_get_device_position(surface,gdk_seat_get_pointer(seat),&px,&py,&flags);
      if(flags&GDK_BUTTON1_MASK) return TRUE;
      d.drag=0;
      if(px>=0 && px<gdk_window_get_width(surface) && py>=0 && py<48) d.Close();
      return FALSE;
    },this);
  }


  void Send(const char* kind, FlValue* map=nullptr) {
    if (!map) map=fl_value_new_map();
    fl_value_set_string_take(map,"kind",fl_value_new_string(kind));
    fl_value_set_string_take(map,"texture",fl_value_new_int(id));
    fl_method_channel_invoke_method(channel,"event",map,nullptr,nullptr,nullptr);
    fl_value_unref(map);
  }
  void Close() { Send("close"); }
  void Toggle() {
    full=!full;
    if(full) gtk_window_fullscreen(GTK_WINDOW(window));
    else gtk_window_unfullscreen(GTK_WINDOW(window));
  }
  void Save(){
    if(full || gtk_window_is_maximized(GTK_WINDOW(window))) return;
    int a,b,w,h;
    gtk_window_get_position(GTK_WINDOW(window),&a,&b);
    gtk_window_get_size(GTK_WINDOW(window),&w,&h);
    g_autofree char* data=g_strdup_printf("%d %d %d %d",a,b,w,h);
    g_file_set_contents(position.c_str(),data,-1,nullptr);
  }
  void Mount(FlEngine* engine, FlValue* args){
    slot=fl_value_get_int(fl_value_lookup_string(args,"slot"));
    app=fl_value_get_bool(fl_value_lookup_string(args,"app"));
    auto* view=fl_view_new_for_engine(engine);
    const auto view_id = fl_view_get_id(view);
    g_object_set_data(G_OBJECT(window), "openremote-view-id",
                      GINT_TO_POINTER(static_cast<gint>(view_id)));
    const auto name="openremote_native/viewport/"+std::to_string(view_id);
    gtk_container_add(GTK_CONTAINER(window),GTK_WIDGET(view));
    g_autoptr(FlStandardMethodCodec) codec=fl_standard_method_codec_new();
    bridge=fl_method_channel_new(fl_engine_get_binary_messenger(fl_view_get_engine(view)),
      name.c_str(),FL_METHOD_CODEC(codec));
    fl_method_channel_set_method_call_handler(bridge,[](FlMethodChannel*,FlMethodCall* call,gpointer ptr){
      auto& d=*static_cast<Detached*>(ptr);
      auto* win=GTK_WINDOW(d.window);
      std::string op=fl_method_call_get_name(call);
      if(op=="state"){
        g_autoptr(FlValue) data=fl_value_new_map();
        fl_value_set_string_take(data,"title",fl_value_new_string(gtk_window_get_title(win)));
        fl_value_set_string_take(data,"slot",fl_value_new_int(d.slot));
        fl_value_set_string_take(data,"app",fl_value_new_bool(d.app));
        fl_value_set_string_take(data,"texture",fl_value_new_int(d.id));
        fl_value_set_string_take(data,"full",fl_value_new_bool(d.full));
        fl_value_set_string_take(data,"maximized",fl_value_new_bool(gtk_window_is_maximized(win)));
        fl_method_call_respond_success(call,data,nullptr);
        return;
      }
      if(op=="close") d.Close();
      else if(op=="full") d.Toggle();
      else if(op=="maximize"){
        if(gtk_window_is_maximized(win)) gtk_window_unmaximize(win);
        else gtk_window_maximize(win);
      }else if(op=="minimize") gtk_window_iconify(win);
      else if(op=="drag"){
        auto* seat=gdk_display_get_default_seat(gtk_widget_get_display(d.window));
        int px,py;
        gdk_device_get_position(gdk_seat_get_pointer(seat),nullptr,&px,&py);
        gtk_window_begin_move_drag(win,1,px,py,GDK_CURRENT_TIME);
        d.WatchDrag();
      }
      fl_method_call_respond_success(call,nullptr,nullptr);
    },this,nullptr);
  }
  void Notify(const char* method) {
    g_autoptr(FlValue) data=fl_value_new_map();
    fl_value_set_string_take(data,"full",fl_value_new_bool(full));
    fl_value_set_string_take(data,"maximized",fl_value_new_bool(gtk_window_is_maximized(GTK_WINDOW(window))));
    fl_method_channel_invoke_method(bridge,method,data,nullptr,nullptr,nullptr);
  }

  Detached(FlEngine* engine,GtkWindow* main,FlMethodChannel* ch,RemoteTexture* t,FlValue* args):
      parent(main),channel(ch),texture(reinterpret_cast<RemoteTexture*>(g_object_ref(t))){
    auto arg=[args](const char* k){return fl_value_lookup_string(args,k);};
    id=fl_value_get_int(arg("texture"));
    auto* display=gtk_widget_get_display(GTK_WIDGET(parent));
    window=gtk_window_new(GTK_WINDOW_TOPLEVEL);
    auto* spacer=gtk_box_new(GTK_ORIENTATION_HORIZONTAL,0);
    gtk_window_set_titlebar(GTK_WINDOW(window),spacer);
    gtk_widget_set_no_show_all(spacer,TRUE);
    gtk_widget_hide(spacer);
    gtk_style_context_add_class(gtk_widget_get_style_context(window),"openremote");
    gtk_window_set_title(GTK_WINDOW(window),fl_value_get_string(arg("title")));
    gtk_window_set_default_size(GTK_WINDOW(window),760,430);
    g_autofree char* dir=g_build_filename(g_get_user_config_dir(),"openremote","windows",nullptr);
    g_mkdir_with_parents(dir,0700);
    g_autofree char* hash=g_compute_checksum_for_string(G_CHECKSUM_SHA256,fl_value_get_string(arg("key")),-1);
    position=std::string(dir)+"/"+hash;
    g_autofree char* data=nullptr;
    int a,b,w,h;
    if(g_file_get_contents(position.c_str(),&data,nullptr,nullptr) && sscanf(data,"%d %d %d %d",&a,&b,&w,&h)==4){
      GdkRectangle r{};
      gdk_monitor_get_workarea(gdk_display_get_monitor_at_point(display,a,b),&r);
      gtk_window_move(GTK_WINDOW(window),std::clamp(a,r.x,r.x+r.width-80),std::clamp(b,r.y,r.y+r.height-60));
      gtk_window_set_default_size(GTK_WINDOW(window),std::min(w,r.width),std::min(h,r.height));
    }
    g_signal_connect(window,"delete-event",G_CALLBACK(+[](GtkWidget*,GdkEvent*,Detached* d)->gboolean{
      d->Close();return TRUE;
    }),this);
    g_signal_connect(window,"focus-out-event",G_CALLBACK(+[](GtkWidget*,GdkEvent*,Detached* d)->gboolean{
      d->Send("release");return FALSE;
    }),this);
    g_signal_connect(window,"configure-event",G_CALLBACK(+[](GtkWidget*,GdkEvent*,Detached* d)->gboolean{
      d->moving=true;
      auto* surface=gtk_widget_get_window(d->window);
      if(surface){
        GdkModifierType flags{};
        auto* seat=gdk_display_get_default_seat(gdk_window_get_display(surface));
        gdk_window_get_device_position(surface,gdk_seat_get_pointer(seat),nullptr,nullptr,&flags);
        if(flags&GDK_BUTTON1_MASK) d->WatchDrag();
      }
      return FALSE;
    }),this);
    Mount(engine,args);
    g_signal_connect(window,"focus-in-event",G_CALLBACK(+[](GtkWidget*,GdkEvent*,Detached* d)->gboolean{
      d->Notify("focus"); return FALSE;
    }),this);
    g_signal_connect(window,"window-state-event",G_CALLBACK(+[](GtkWidget*,GdkEventWindowState* e,Detached* d)->gboolean{
      d->full=(e->new_window_state&GDK_WINDOW_STATE_FULLSCREEN)!=0;
      d->Notify("state"); return FALSE;
    }),this);
    gtk_widget_show_all(window);
    int index=fl_value_get_int(arg("monitor"));
    auto* primary=gdk_display_get_monitor_at_window(display,gtk_widget_get_window(GTK_WIDGET(parent)));
    for(int i=0;index>=0 && i<gdk_display_get_n_monitors(display);++i){
      auto* monitor=gdk_display_get_monitor(display,i);
      if(monitor==primary || index--!=0) continue;
      GdkRectangle r{};
      gdk_monitor_get_geometry(monitor,&r);
      gtk_window_move(GTK_WINDOW(window),r.x,r.y);
      Toggle();
    }
    timer=g_timeout_add(1000,[](gpointer p)->gboolean{
      auto& d=*static_cast<Detached*>(p);
      if(d.moving){d.Save();d.moving=false;}
      return TRUE;
    },this);
  }
  ~Detached(){
    g_source_remove(timer);
    if(drag) g_source_remove(drag);
    Save();
    fl_method_channel_set_method_call_handler(bridge,nullptr,nullptr,nullptr);
    g_signal_handlers_disconnect_by_data(window,this);
    gtk_widget_destroy(window);
    g_object_unref(bridge);
    g_object_unref(texture);
  }
};
struct DetachedGroup {
  FlEngine* engine;
  GtkWindow* parent;
  FlTextureRegistrar* registrar;
  std::map<gint64,std::unique_ptr<Detached>> active;
};
}  // namespace

void AttachDetached(GtkWindow* window,FlView* view){
  auto* engine=fl_view_get_engine(view);
  auto* group=new DetachedGroup{engine,window,fl_engine_get_texture_registrar(engine),{}};
  g_autoptr(FlStandardMethodCodec) codec=fl_standard_method_codec_new();
  g_autoptr(FlMethodChannel) channel=fl_method_channel_new(fl_engine_get_binary_messenger(engine),
      "openremote_native/detached",FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(channel,[](FlMethodChannel* ch,FlMethodCall* call,gpointer data){
    auto& group=*static_cast<DetachedGroup*>(data);
    std::string op=fl_method_call_get_name(call);
    auto* args=fl_method_call_get_args(call);
    if(op=="focus") gtk_window_present(group.parent);
    else{
      auto id=fl_value_get_int(fl_value_lookup_string(args,"texture"));
      if(op=="hide")group.active.erase(id);
      else if(op=="show"){
        auto* t=FL_TEXTURE_REGISTRAR_GET_IFACE(group.registrar)->lookup_texture(group.registrar,id);
        if(t && G_TYPE_CHECK_INSTANCE_TYPE(t,remote_texture_get_type())){
          auto& entry=group.active[id];
          if(!entry)entry=std::make_unique<Detached>(group.engine,group.parent,ch,reinterpret_cast<RemoteTexture*>(t),args);
          else gtk_window_set_title(GTK_WINDOW(entry->window),fl_value_get_string(fl_value_lookup_string(args,"title")));
        }
      }
    }
    fl_method_call_respond_success(call,nullptr,nullptr);
  },group,[](gpointer p){delete static_cast<DetachedGroup*>(p);});
}
