// SPDX-License-Identifier: GPL-3.0-only
#include "DriftDNS.h"
#include <arpa/inet.h>
#include <arpa/nameser.h>
#include <poll.h>
#include <resolv.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int drift_dns_ipv4(const char *host, const char *server, unsigned index, uint8_t *out) {
    struct sockaddr_in endpoint = {.sin_len = sizeof(endpoint), .sin_family = AF_INET, .sin_port = htons(53)};
    if (!index || !host || !*host || !server || !out ||
        inet_pton(AF_INET, server, &endpoint.sin_addr) != 1) return 0;
    unsigned char question[512], answer[4096];
    // libresolv formats and parses packets only. It must never choose the route.
    struct __res_state state = {0};
    if (res_ninit(&state)) return 0;
    int len = res_nmkquery(&state, ns_o_query, host, ns_c_in, ns_t_a, NULL, 0, NULL,
                           question, sizeof(question));
    res_ndestroy(&state);
    if (len < NS_HFIXEDSZ) return 0;
    arc4random_buf(question, 2);
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return 0;
    int found = 0;
    struct pollfd p = {.fd = fd, .events = POLLIN};
    if (setsockopt(fd, IPPROTO_IP, IP_BOUND_IF, &index, sizeof(index)) ||
        connect(fd, (struct sockaddr *)&endpoint, sizeof(endpoint)) ||
        send(fd, question, len, 0) != len || poll(&p, 1, 2500) != 1) goto done;
    ssize_t n = recv(fd, answer, sizeof(answer), MSG_DONTWAIT);
    ns_msg msg;
    if (n < NS_HFIXEDSZ || memcmp(answer, question, 2) ||
        ns_initparse(answer, (int)n, &msg) || !ns_msg_getflag(msg, ns_f_qr) ||
        ns_msg_getflag(msg, ns_f_tc) || ns_msg_getflag(msg, ns_f_rcode) ||
        res_queriesmatch(question, question + len, answer, answer + n) != 1) goto done;
    for (int i = 0; i < ns_msg_count(msg, ns_s_an); ++i) {
        ns_rr rr;
        if (ns_parserr(&msg, ns_s_an, i, &rr)) break;
        if (ns_rr_class(rr) == ns_c_in && ns_rr_type(rr) == ns_t_a && ns_rr_rdlen(rr) == 4) {
            memcpy(out, ns_rr_rdata(rr), 4);
            found = 1;
            break;
        }
    }
done:
    close(fd);
    return found;
}
