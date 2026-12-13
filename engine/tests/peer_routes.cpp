// Standalone adapter-selection fixture. Compile with c++ -std=c++17.
#include <algorithm>
#include <cassert>
#include <string>
#include <vector>
struct address_type {
    int id;
    bool is_v4() const { return true; }
    bool operator==(address_type a) const { return a.id == id; }
    bool operator!=(address_type a) const { return a.id != id; }
};
struct ip_interface { address_type interface_address; std::string name; };
using error_code = bool;
address_type make_address(char const*, bool& err) { err = true; return {}; }
struct settings_pack { enum { proxy_type, none = 0 }; };
struct settings { int proxy; int get_int(int) const { return proxy; } };
struct peer {
    int id, rate;
    peer local_endpoint() const { return *this; }
    address_type address() const { return {id}; }
    bool is_disconnecting() const { return false; }
    peer statistics() const { return *this; }
    int download_payload_rate() const { return rate; }
};
std::string select_route(unsigned m_interface_index, int proxy, std::vector<peer*> m_connections) {
    std::vector<std::string> m_outgoing_interfaces{"wifi", "usb"};
    std::vector<ip_interface> m_cached_interfaces{{{1},"wifi"},{{2},"usb"}};
    settings m_settings{proxy};
    address_type remote_address{3};
    m_interface_index %= m_outgoing_interfaces.size();
    #include "../src/peer_routes.inc"
    return ifname;
}
int main() {
    peer wifi{1,0}, usb{2,1000};
    for (unsigned i=0; i<10000; ++i) {
        assert(select_route(i,0,{&wifi,&usb}) == "usb");
        assert(select_route(i,0,{&wifi}) == (i%2 ? "usb" : "wifi"));
        assert(select_route(i,1,{&wifi,&usb}) == (i%2 ? "usb" : "wifi"));
        assert(select_route(i,0,{&wifi,&usb,&usb,&usb}) == "wifi");
    }
}
