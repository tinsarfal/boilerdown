// Exercise ordinary ARP and solicited IPv6 exchanges entirely in memory.
#define main gwprobe_cli
#include "../gwprobe.c"
#undef main
#include <assert.h>

int main(void) {
    struct ifinfo local = {.mac = {2, 0, 0, 0, 0, 2}};
    struct in_addr gateway4;
    struct in6_addr gateway6, multicast;
    const uint8_t router[] = {0, 0, 0x0c, 0x9f, 0xf6, 0xa4};
    const uint8_t broadcast[] = {255, 255, 255, 255, 255, 255};
    uint8_t frame[128], result[6];
    assert(inet_pton(AF_INET, "192.0.2.2", &local.ip4) == 1);
    assert(inet_pton(AF_INET, "192.0.2.1", &gateway4) == 1);
    assert(inet_pton(AF_INET6, "fe80::2", &local.ll6) == 1);
    assert(inet_pton(AF_INET6, "fe80::1234:5678", &gateway6) == 1);
    assert(inet_pton(AF_INET6, "ff02::1:ff34:5678", &multicast) == 1);

    assert(build_arp(frame, &local, gateway4) == 60);
    assert(memcmp(frame, broadcast, 6) == 0 && memcmp(frame + 6, local.mac, 6) == 0);
    uint8_t *arp = frame + ETH_HLEN;
    assert(memcmp(arp + 14, &local.ip4, 4) == 0 && memcmp(arp + 24, &gateway4, 4) == 0);
    memcpy(frame, local.mac, 6);
    memcpy(frame + 6, router, 6);
    arp[7] = 2;
    memcpy(arp + 8, router, 6);
    memcpy(arp + 14, &gateway4, 4);
    memcpy(arp + 18, local.mac, 6);
    memcpy(arp + 24, &local.ip4, 4);
    assert(match_arp(frame, 60, &local, gateway4, result) && memcmp(result, router, 6) == 0);
    assert(!match_arp(frame, ETH_HLEN, &local, gateway4, result));

    size_t len = build_ns(frame, &local, &gateway6);
    uint8_t *ip = frame + ETH_HLEN, *icmp = ip + IP6_HLEN;
    assert(len == 86 && ip[7] == 255 && memcmp(ip + 24, &multicast, 16) == 0);
    assert(icmp[0] == 135 && icmp[2] == 0xbb && icmp[3] == 0x40);
    memcpy(frame, local.mac, 6);
    memcpy(frame + 6, router, 6);
    memcpy(ip + 8, &gateway6, 16);
    memcpy(ip + 24, &local.ll6, 16);
    icmp[0] = 136;
    icmp[4] = 0x60;
    icmp[24] = 2;
    memcpy(icmp + 26, router, 6);
    // Reference checksum for this standard 32-byte advertisement.
    icmp[2] = 0x45;
    icmp[3] = 0x82;
    assert(match_na(frame, (uint32_t)len, &local, &gateway6, result));
    assert(memcmp(result, router, 6) == 0);
    assert(!match_na(frame, (uint32_t)len - 1, &local, &gateway6, result));
    return 0;
}
