// gwprobe — ask a gateway directly whether it answers address resolution.
//
// Sends an ARP request (IPv4) or Neighbor Solicitation (IPv6) on a raw BPF
// handle, so it bypasses the kernel's neighbor cache and still works while that
// cache entry is pinned by boilerdownd. Needs root (read/write on /dev/bpf*).
//
//   gwprobe arp <ifname> <ipv4>            [timeout_ms]
//   gwprobe ns  <ifname> <ipv6-link-local> [timeout_ms]
//
// Prints the responder's MAC and exits 0; exits 1 if nothing answered within
// the timeout (default 800 ms; the request is re-sent once halfway through);
// exits 2 on any setup error.

#include <sys/types.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <net/bpf.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <ifaddrs.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define ETH_HLEN 14
#define IP6_HLEN 40

static void die(const char *what) {
    fprintf(stderr, "gwprobe: %s: %s\n", what, strerror(errno));
    exit(2);
}

static void fail(const char *msg) {
    fprintf(stderr, "gwprobe: %s\n", msg);
    exit(2);
}

static double now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1e3 + ts.tv_nsec / 1e6;
}

struct ifinfo {
    uint8_t mac[6];
    struct in_addr ip4;
    int have4;
    struct in6_addr ll6;
    int have6;
};

static void get_ifinfo(const char *ifname, struct ifinfo *ii) {
    struct ifaddrs *ifa;
    int havemac = 0;
    memset(ii, 0, sizeof *ii);
    if (getifaddrs(&ifa)) die("getifaddrs");
    for (struct ifaddrs *p = ifa; p; p = p->ifa_next) {
        if (!p->ifa_addr || strcmp(p->ifa_name, ifname)) continue;
        switch (p->ifa_addr->sa_family) {
        case AF_LINK: {
            struct sockaddr_dl *sdl = (struct sockaddr_dl *)p->ifa_addr;
            if (sdl->sdl_alen == 6) { memcpy(ii->mac, LLADDR(sdl), 6); havemac = 1; }
            break;
        }
        case AF_INET:
            if (!ii->have4) { ii->ip4 = ((struct sockaddr_in *)p->ifa_addr)->sin_addr; ii->have4 = 1; }
            break;
        case AF_INET6: {
            struct in6_addr a = ((struct sockaddr_in6 *)p->ifa_addr)->sin6_addr;
            if (IN6_IS_ADDR_LINKLOCAL(&a) && !ii->have6) {
                a.s6_addr[2] = a.s6_addr[3] = 0;  // the kernel embeds the scope id here
                ii->ll6 = a;
                ii->have6 = 1;
            }
            break;
        }
        }
    }
    freeifaddrs(ifa);
    if (!havemac) fail("interface has no Ethernet address");
}

static int open_bpf(const char *ifname, struct bpf_program *prog, u_int *blen) {
    int fd = -1;
    for (int i = 0; i < 256 && fd < 0; i++) {
        char path[16];
        snprintf(path, sizeof path, "/dev/bpf%d", i);
        fd = open(path, O_RDWR);
        if (fd < 0 && errno != EBUSY) {
            if (errno == ENOENT) break;
            die(path);
        }
    }
    if (fd < 0) fail("no free /dev/bpf device");

    struct ifreq ifr;
    memset(&ifr, 0, sizeof ifr);
    strlcpy(ifr.ifr_name, ifname, sizeof ifr.ifr_name);
    u_int one = 1, zero = 0, dlt;
    struct timeval tv = {0, 50000};
    if (ioctl(fd, BIOCSETIF, &ifr) < 0) die("BIOCSETIF");
    if (ioctl(fd, BIOCGDLT, &dlt) < 0) die("BIOCGDLT");
    if (dlt != DLT_EN10MB) fail("interface is not Ethernet-framed");
    if (ioctl(fd, BIOCIMMEDIATE, &one) < 0) die("BIOCIMMEDIATE");
    if (ioctl(fd, BIOCSHDRCMPLT, &one) < 0) die("BIOCSHDRCMPLT");
    if (ioctl(fd, BIOCSSEESENT, &zero) < 0) die("BIOCSSEESENT");
    if (ioctl(fd, BIOCSETF, prog) < 0) die("BIOCSETF");
    if (ioctl(fd, BIOCSRTIMEOUT, &tv) < 0) die("BIOCSRTIMEOUT");
    if (ioctl(fd, BIOCGBLEN, blen) < 0) die("BIOCGBLEN");
    return fd;
}

// Kernel filters: pass only ARP replies / ICMPv6 Neighbor Advertisements.
static struct bpf_insn arp_filter[] = {
    BPF_STMT(BPF_LD + BPF_H + BPF_ABS, 12),
    BPF_JUMP(BPF_JMP + BPF_JEQ + BPF_K, 0x0806, 0, 3),
    BPF_STMT(BPF_LD + BPF_H + BPF_ABS, 20),
    BPF_JUMP(BPF_JMP + BPF_JEQ + BPF_K, 2, 0, 1),
    BPF_STMT(BPF_RET + BPF_K, (u_int)-1),
    BPF_STMT(BPF_RET + BPF_K, 0),
};
static struct bpf_insn na_filter[] = {
    BPF_STMT(BPF_LD + BPF_H + BPF_ABS, 12),
    BPF_JUMP(BPF_JMP + BPF_JEQ + BPF_K, 0x86dd, 0, 5),
    BPF_STMT(BPF_LD + BPF_B + BPF_ABS, ETH_HLEN + 6),
    BPF_JUMP(BPF_JMP + BPF_JEQ + BPF_K, 58, 0, 3),
    BPF_STMT(BPF_LD + BPF_B + BPF_ABS, ETH_HLEN + IP6_HLEN),
    BPF_JUMP(BPF_JMP + BPF_JEQ + BPF_K, 136, 0, 1),
    BPF_STMT(BPF_RET + BPF_K, (u_int)-1),
    BPF_STMT(BPF_RET + BPF_K, 0),
};

static uint16_t icmp6_cksum(const struct in6_addr *src, const struct in6_addr *dst,
                            const uint8_t *icmp, size_t len) {
    uint32_t sum = 0;
    for (int i = 0; i < 16; i += 2) {
        sum += ((uint32_t)src->s6_addr[i] << 8) | src->s6_addr[i + 1];
        sum += ((uint32_t)dst->s6_addr[i] << 8) | dst->s6_addr[i + 1];
    }
    sum += (uint32_t)len + 58;  // pseudo-header: upper-layer length + next header
    for (size_t i = 0; i + 1 < len; i += 2) sum += ((uint32_t)icmp[i] << 8) | icmp[i + 1];
    if (len & 1) sum += (uint32_t)icmp[len - 1] << 8;
    while (sum >> 16) sum = (sum & 0xffff) + (sum >> 16);
    return (uint16_t)~sum;
}

static size_t build_arp(uint8_t *f, const struct ifinfo *ii, struct in_addr target) {
    memset(f, 0, 60);  // pad to the Ethernet minimum
    memset(f, 0xff, 6);
    memcpy(f + 6, ii->mac, 6);
    f[12] = 0x08; f[13] = 0x06;
    uint8_t *a = f + ETH_HLEN;
    a[0] = 0; a[1] = 1;        // htype Ethernet
    a[2] = 0x08; a[3] = 0x00;  // ptype IPv4
    a[4] = 6; a[5] = 4;
    a[6] = 0; a[7] = 1;        // op request
    memcpy(a + 8, ii->mac, 6);
    memcpy(a + 14, &ii->ip4, 4);
    memcpy(a + 24, &target, 4);
    return 60;
}

static size_t build_ns(uint8_t *f, const struct ifinfo *ii, const struct in6_addr *target) {
    struct in6_addr dst;
    memset(&dst, 0, sizeof dst);  // solicited-node multicast ff02::1:ffXX:XXXX
    dst.s6_addr[0] = 0xff; dst.s6_addr[1] = 0x02;
    dst.s6_addr[11] = 0x01; dst.s6_addr[12] = 0xff;
    memcpy(dst.s6_addr + 13, target->s6_addr + 13, 3);

    memset(f, 0, ETH_HLEN + IP6_HLEN + 32);
    f[0] = 0x33; f[1] = 0x33; f[2] = 0xff;
    memcpy(f + 3, target->s6_addr + 13, 3);
    memcpy(f + 6, ii->mac, 6);
    f[12] = 0x86; f[13] = 0xdd;

    uint8_t *ip = f + ETH_HLEN;
    ip[0] = 0x60;
    ip[5] = 32;   // payload length
    ip[6] = 58;   // ICMPv6
    ip[7] = 255;  // hop limit required by RFC 4861
    memcpy(ip + 8, &ii->ll6, 16);
    memcpy(ip + 24, &dst, 16);

    uint8_t *icmp = ip + IP6_HLEN;
    icmp[0] = 135;  // Neighbor Solicitation
    memcpy(icmp + 8, target, 16);
    icmp[24] = 1;   // option: source link-layer address
    icmp[25] = 1;
    memcpy(icmp + 26, ii->mac, 6);
    uint16_t ck = icmp6_cksum(&ii->ll6, &dst, icmp, 32);
    icmp[2] = ck >> 8;
    icmp[3] = ck & 0xff;
    return ETH_HLEN + IP6_HLEN + 32;
}

static int usable_mac(const uint8_t *mac) {
    static const uint8_t zero[6];
    return !(mac[0] & 1) && memcmp(mac, zero, sizeof zero) != 0;
}

static int match_arp(const uint8_t *p, uint32_t cap, const struct ifinfo *ii,
                     struct in_addr target, uint8_t mac[6]) {
    if (cap < ETH_HLEN + 28 || p[12] != 0x08 || p[13] != 0x06) return 0;
    const uint8_t *a = p + ETH_HLEN;
    static const uint8_t eth_ip_reply[] = {0, 1, 8, 0, 6, 4, 0, 2};
    if (memcmp(a, eth_ip_reply, sizeof eth_ip_reply) || !usable_mac(a + 8)) return 0;
    if (memcmp(a + 14, &target, 4) || memcmp(a + 24, &ii->ip4, 4) ||
        memcmp(a + 18, ii->mac, 6)) return 0;
    memcpy(mac, a + 8, 6);
    return 1;
}

static int match_na(const uint8_t *p, uint32_t cap, const struct ifinfo *ii,
                    const struct in6_addr *target, uint8_t mac[6]) {
    if (cap < ETH_HLEN + IP6_HLEN + 24 || p[12] != 0x86 || p[13] != 0xdd) return 0;
    const uint8_t *ip = p + ETH_HLEN, *icmp = ip + IP6_HLEN;
    size_t len = ((size_t)ip[4] << 8) | ip[5];
    if ((ip[0] >> 4) != 6 || ip[6] != 58 || ip[7] != 255 || icmp[0] != 136 ||
        icmp[1] != 0 || !(icmp[4] & 0x40) || len < 24 || len > cap - ETH_HLEN - IP6_HLEN) return 0;
    if (memcmp(icmp + 8, target, 16) || memcmp(ip + 24, &ii->ll6, 16)) return 0;
    struct in6_addr src;
    memcpy(&src, ip + 8, sizeof src);
    if (IN6_IS_ADDR_MULTICAST(target) || IN6_IS_ADDR_MULTICAST(&src) ||
        IN6_IS_ADDR_UNSPECIFIED(&src) || icmp6_cksum(&src, &ii->ll6, icmp, len)) return 0;
    // An Ethernet router answering our multicast solicitation supplies a TLLA.
    const uint8_t *answer = NULL;
    for (size_t off = 24; off < len;) {
        if (len - off < 2) return 0;
        size_t olen = (size_t)icmp[off + 1] * 8;
        if (olen == 0 || olen > len - off) return 0;
        if (icmp[off] == 2) {
            if (olen != 8 || (answer && memcmp(answer, icmp + off + 2, 6))) return 0;
            answer = icmp + off + 2;
        }
        off += olen;
    }
    if (!answer || !usable_mac(answer)) return 0;
    memcpy(mac, answer, 6);
    return 1;
}

int main(int argc, char **argv) {
    if (argc < 4 || argc > 5 || (strcmp(argv[1], "arp") && strcmp(argv[1], "ns"))) {
        fprintf(stderr, "usage: gwprobe arp|ns <ifname> <address> [timeout_ms]\n");
        return 2;
    }
    int v6 = !strcmp(argv[1], "ns");
    const char *ifname = argv[2];
    double timeout = 800;
    if (argc == 5) {
        char *end;
        timeout = strtod(argv[4], &end);
        if (*end || !isfinite(timeout) || timeout <= 0) fail("bad timeout");
    }

    struct ifinfo ii;
    get_ifinfo(ifname, &ii);

    struct in_addr t4;
    struct in6_addr t6;
    char addr[INET6_ADDRSTRLEN + IFNAMSIZ];
    if (strlcpy(addr, argv[3], sizeof addr) >= sizeof addr) fail("address too long");
    char *pct = strchr(addr, '%');
    if (pct) {
        char numeric_zone[16];
        unsigned index = if_nametoindex(ifname);
        snprintf(numeric_zone, sizeof numeric_zone, "%u", index);
        if (!v6 || (strcmp(pct + 1, ifname) && (!index || strcmp(pct + 1, numeric_zone)))) {
            fail("address scope differs from interface");
        }
        *pct = 0;
    }
    if (v6) {
        if (inet_pton(AF_INET6, addr, &t6) != 1) fail("bad IPv6 address");
        if (!ii.have6) fail("interface has no IPv6 link-local address");
    } else {
        if (inet_pton(AF_INET, addr, &t4) != 1) fail("bad IPv4 address");
        if (!ii.have4) fail("interface has no IPv4 address");
    }

    struct bpf_program prog;
    if (v6) { prog.bf_len = sizeof na_filter / sizeof na_filter[0]; prog.bf_insns = na_filter; }
    else    { prog.bf_len = sizeof arp_filter / sizeof arp_filter[0]; prog.bf_insns = arp_filter; }
    u_int blen;
    int fd = open_bpf(ifname, &prog, &blen);

    uint8_t frame[128];
    size_t flen = v6 ? build_ns(frame, &ii, &t6) : build_arp(frame, &ii, t4);
    uint8_t *buf = malloc(blen);
    if (!buf) die("malloc");

    double start = now_ms();
    int resent = 0;
    if (write(fd, frame, flen) != (ssize_t)flen) die("write");
    while (now_ms() - start < timeout) {
        if (!resent && now_ms() - start >= timeout / 2) {
            if (write(fd, frame, flen) != (ssize_t)flen) die("write");
            resent = 1;
        }
        ssize_t n = read(fd, buf, blen);
        if (n < 0) {
            if (errno == EINTR || errno == EAGAIN) continue;
            die("read");
        }
        for (size_t off = 0; off < (size_t)n;) {
            size_t remaining = (size_t)n - off;
            struct bpf_hdr h;
            const size_t header = offsetof(struct bpf_hdr, bh_hdrlen) + sizeof h.bh_hdrlen;
            if (remaining < header) break;
            memcpy(&h, buf + off, header);
            if (h.bh_hdrlen < header || h.bh_hdrlen > remaining ||
                h.bh_caplen > remaining - h.bh_hdrlen) break;
            const uint8_t *pkt = buf + off + h.bh_hdrlen;
            uint8_t mac[6];
            int ok = v6 ? match_na(pkt, h.bh_caplen, &ii, &t6, mac)
                        : match_arp(pkt, h.bh_caplen, &ii, t4, mac);
            if (ok) {
                printf("%02x:%02x:%02x:%02x:%02x:%02x\n", mac[0], mac[1], mac[2], mac[3], mac[4], mac[5]);
                free(buf);
                close(fd);
                return 0;
            }
            off += BPF_WORDALIGN((size_t)h.bh_hdrlen + h.bh_caplen);
        }
    }
    free(buf);
    close(fd);
    return 1;
}
