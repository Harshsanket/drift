// SPDX-License-Identifier: GPL-3.0-only
#pragma once
#include <stdint.h>

// Resolve an IPv4 destination using the profile resolver on one interface.
int drift_dns_ipv4(const char *host, const char *server, unsigned index, uint8_t *out);
