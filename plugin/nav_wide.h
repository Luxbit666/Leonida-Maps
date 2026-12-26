/* See nav_wide.c. nav_wide_init returns 1 on success. */
#pragma once
#include <vise.h>

int nav_wide_init(const vise_host_api_v1 *host);
void nav_wide_shutdown(const vise_host_api_v1 *host);
