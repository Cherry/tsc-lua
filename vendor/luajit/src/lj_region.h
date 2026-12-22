/*
** Regions: objects made by copies of the process (tsc-lua).
*/

#ifndef _LJ_REGION_H
#define _LJ_REGION_H

#include "lj_def.h"

extern uintptr_t lj_region_base;
extern size_t lj_region_size;
extern int lj_region_inside;	/* This process is a copy that entered its region. */

/* Whether p is in a region. There is none while the size is zero. */
#define lj_region_has(p)	((uintptr_t)(p) - lj_region_base < lj_region_size)

#endif
