// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#include "lan_discovery.h"

#include <avahi-client/client.h>
#include <avahi-client/lookup.h>
#include <avahi-client/publish.h>
#include <avahi-common/error.h>
#include <avahi-glib/glib-watch.h>

#include <map>
#include <string>
#include <utility>

namespace {
constexpr char kType[] = "_openremote._tcp";

std::string Text(FlValue* args, const char* key) {
  auto* value = fl_value_lookup_string(args, key);
  return value && fl_value_get_type(value) == FL_VALUE_TYPE_STRING
             ? fl_value_get_string(value) : "";
}

// nsd 5 has no Linux plugin. Implement just the IPv4 DNS-SD operations used
// by LanDirectory, on Flutter's GLib thread. Never advertise account data.
struct Discovery {
  FlMethodChannel* channel;  // The method handler owns this object.
  AvahiGLibPoll* poll = avahi_glib_poll_new(nullptr, G_PRIORITY_DEFAULT);
  AvahiClient* client = nullptr;
  AvahiEntryGroup* group = nullptr;
  AvahiServiceBrowser* browser = nullptr;
  std::string registration, search, local_name;
  guint deadline = 0;

  struct Peer {
    AvahiServiceResolver* resolver;
    std::string address;
    uint16_t port = 0;
  };
  std::map<std::string, Peer> peers;

  explicit Discovery(FlMethodChannel* ch) : channel(ch) {}

  ~Discovery() {
    Stop();
    Withdraw();
    if (client) avahi_client_free(client);
    if (poll) avahi_glib_poll_free(poll);
  }

  bool Connect() {
    if (client && avahi_client_get_state(client) == AVAHI_CLIENT_FAILURE) {
      Stop();
      Withdraw();
      avahi_client_free(client);
      client = nullptr;
    }
    if (!client && poll) {
      client = avahi_client_new(avahi_glib_poll_get(poll), AvahiClientFlags(0),
                                nullptr, nullptr, nullptr);
    }
    return client && avahi_client_get_state(client) == AVAHI_CLIENT_S_RUNNING;
  }

  void Emit(const char* event, const std::string& id,
            const std::string& name = "", const Peer* peer = nullptr,
            const char* error = nullptr) {
    g_autoptr(FlValue) result = fl_value_new_map();
    auto put = [&](const char* key, const std::string& value) {
      fl_value_set_string_take(result, key, fl_value_new_string(value.c_str()));
    };
    put("handle", id);
    if (!name.empty()) {
      put("service.name", name);
      put("service.type", kType);
    }
    if (peer) {
      put("service.addresses", peer->address);
      fl_value_set_string_take(result, "service.port", fl_value_new_int(peer->port));
    }
    if (error) {
      put("error.cause", "internalError");
      put("error.message", error);
    }
    fl_method_channel_invoke_method(channel, event, result, nullptr, nullptr, nullptr);
  }

  void Stop() {
    if (browser) avahi_service_browser_free(browser);
    browser = nullptr;
    for (const auto& entry : peers)
      avahi_service_resolver_free(entry.second.resolver);
    peers.clear();
    search.clear();
  }

  void Withdraw() {
    if (deadline) g_source_remove(std::exchange(deadline, 0));
    if (group) avahi_entry_group_free(group);
    group = nullptr;
    registration.clear();
  }

  void Reject(const char* message) {
    Emit("onRegistrationFailed", registration, "", nullptr, message);
    Withdraw();
  }

  static void Published(AvahiEntryGroup*, AvahiEntryGroupState state, void* data) {
    auto* self = static_cast<Discovery*>(data);
    if (!self->deadline) return;
    if (state == AVAHI_ENTRY_GROUP_ESTABLISHED) {
      g_source_remove(std::exchange(self->deadline, 0));
      self->Emit("onRegistrationSuccessful", self->registration, self->local_name);
    } else if (state == AVAHI_ENTRY_GROUP_COLLISION || state == AVAHI_ENTRY_GROUP_FAILURE) {
      self->Reject("Avahi could not publish OpenRemote");
    }
  }

  void Publish(const std::string& id, int64_t port) {
    if (!registration.empty() && deadline) Reject("Registration superseded");
    Withdraw();
    const bool running = Connect();
    registration = id;
    if (port <= 0 || port > 65535 || !running) {
      Reject("Invalid port or Avahi unavailable");
      return;
    }
    local_name = "OpenRemote-" + std::to_string(port);
    group = avahi_entry_group_new(client, Published, this);
    if (!group) {
      Reject("Could not create Avahi entry group");
      return;
    }
    int rc = avahi_entry_group_add_service(
        group, AVAHI_IF_UNSPEC, AVAHI_PROTO_INET, AVAHI_PUBLISH_USE_MULTICAST,
        local_name.c_str(), kType, "local", nullptr, port, nullptr);
    if (rc >= 0) rc = avahi_entry_group_commit(group);
    if (rc < 0) {
      Reject(avahi_strerror(rc));
      return;
    }
    deadline = g_timeout_add_seconds(6, [](gpointer data) -> gboolean {
      auto* self = static_cast<Discovery*>(data);
      self->deadline = 0;
      self->Reject("Avahi publication timed out");
      return G_SOURCE_REMOVE;
    }, this);
  }

  // nsd keys services by name and type alone. Keep different interfaces
  // distinct without changing the name published over multicast.
  static std::string Key(int iface, const char* name) {
    return std::to_string(iface) + ":" + name;
  }

  static void Resolved(AvahiServiceResolver* resolver, int iface, AvahiProtocol,
                       AvahiResolverEvent event, const char* name, const char*,
                       const char*, const char*, const AvahiAddress* address,
                       uint16_t port, AvahiStringList*, AvahiLookupResultFlags,
                       void* data) {
    auto* self = static_cast<Discovery*>(data);
    auto key = Key(iface, name);
    auto it = self->peers.find(key);
    if (it == self->peers.end() || it->second.resolver != resolver) return;
    auto& peer = it->second;
    char ip[AVAHI_ADDRESS_STR_MAX] = {};
    if (event == AVAHI_RESOLVER_FOUND && address && port)
      avahi_address_snprint(ip, sizeof(ip), address);
    if (peer.address == ip && peer.port == port) return;
    if (!peer.address.empty()) self->Emit("onServiceLost", self->search, key);
    peer.address = ip;
    peer.port = port;
    if (!peer.address.empty())
      self->Emit("onServiceDiscovered", self->search, key);
  }

  static void Browse(AvahiServiceBrowser*, int iface, AvahiProtocol protocol,
                     AvahiBrowserEvent event, const char* name, const char* type,
                     const char* domain, AvahiLookupResultFlags flags, void* data) {
    auto* self = static_cast<Discovery*>(data);
    if (event != AVAHI_BROWSER_NEW && event != AVAHI_BROWSER_REMOVE) return;
    auto key = Key(iface, name);
    auto it = self->peers.find(key);
    if (event == AVAHI_BROWSER_REMOVE) {
      if (it == self->peers.end()) return;
      if (!it->second.address.empty()) self->Emit("onServiceLost", self->search, key);
      avahi_service_resolver_free(it->second.resolver);
      self->peers.erase(it);
      return;
    }
    if ((flags & AVAHI_LOOKUP_RESULT_OUR_OWN) || it != self->peers.end() ||
        self->peers.size() >= 128) return;
    auto* resolver = avahi_service_resolver_new(
        self->client, iface, protocol, name, type, domain, AVAHI_PROTO_INET,
        AVAHI_LOOKUP_USE_MULTICAST, Resolved, self);
    if (resolver) self->peers.emplace(key, Peer{resolver, {}});
  }

  void Start(const std::string& id) {
    Stop();
    if (Connect()) {
      browser = avahi_service_browser_new(client, AVAHI_IF_UNSPEC, AVAHI_PROTO_INET,
                                          kType, "local", AVAHI_LOOKUP_USE_MULTICAST,
                                          Browse, this);
    }
    if (browser) {
      search = id;
      Emit("onDiscoveryStartSuccessful", id);
    } else {
      Emit("onDiscoveryStartFailed", id, "", nullptr, "Avahi discovery unavailable");
    }
  }

  void Dispatch(FlMethodCall* call) {
    const std::string method = fl_method_call_get_name(call);
    auto* args = fl_method_call_get_args(call);
    if (!args || fl_value_get_type(args) != FL_VALUE_TYPE_MAP ||
        Text(args, "handle").empty()) {
      fl_method_call_respond_error(call, "illegalArgument", "Missing handle", nullptr, nullptr);
      return;
    }
    const auto id = Text(args, "handle");
    if (method == "stopDiscovery") {
      if (search == id) Stop();
      Emit("onDiscoveryStopSuccessful", id);
    } else if (method == "unregister") {
      if (registration == id) Withdraw();
      Emit("onUnregistrationSuccessful", id);
    } else if (Text(args, "service.type") != kType) {
      fl_method_call_respond_error(call, "illegalArgument", "Unknown service", nullptr, nullptr);
      return;
    } else if (method == "register") {
      auto* port = fl_value_lookup_string(args, "service.port");
      Publish(id, port && fl_value_get_type(port) == FL_VALUE_TYPE_INT
                      ? fl_value_get_int(port) : 0);
    } else if (method == "startDiscovery") {
      Start(id);
    } else if (method == "resolve") {
      // nsd auto-resolves each discovery. Use only addresses from Avahi.
      auto name = Text(args, "service.name");
      auto it = peers.find(name);
      if (it != peers.end() && !it->second.address.empty())
        Emit("onResolveSuccessful", id, name, &it->second);
      else
        Emit("onResolveFailed", id, "", nullptr, "Service no longer available");
    } else {
      fl_method_call_respond_not_implemented(call, nullptr);
      return;
    }
    fl_method_call_respond_success(call, nullptr, nullptr);
  }
};
}  // namespace

void AttachLanDiscovery(FlBinaryMessenger* messenger) {
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  g_autoptr(FlMethodChannel) channel = fl_method_channel_new(
      messenger, "com.haberey/nsd", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(
      channel, [](FlMethodChannel*, FlMethodCall* call, gpointer data) {
        static_cast<Discovery*>(data)->Dispatch(call);
      }, new Discovery(channel),
      [](gpointer data) { delete static_cast<Discovery*>(data); });
}
