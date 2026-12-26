/* See transit_feed.c. transit_init returns 1 on success; call transit_tick every tick. */
#pragma once
#include <vise.h>

int transit_init(const vise_host_api_v1 *host);
void transit_tick(double dt);
void transit_shutdown(const vise_host_api_v1 *host);
