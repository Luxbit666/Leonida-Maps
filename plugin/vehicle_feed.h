/* See vehicle_feed.c. vehicle_init returns 1 on success; call vehicle_tick every tick. */
#pragma once
#include <vise.h>

int vehicle_init(const vise_host_api_v1 *host);
void vehicle_tick(double dt);
void vehicle_shutdown(const vise_host_api_v1 *host);
