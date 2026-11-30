#import <Foundation/Foundation.h>
#include <stdint.h>

#ifndef ARMAN_HEV_BRIDGE_H
#define ARMAN_HEV_BRIDGE_H

int arman_hev_run(const char *configPath, int32_t fileDescriptor);
void arman_hev_quit(void);

#endif
