// SPDX-License-Identifier: GPL-2.0-only
/*
 * s8-gbm-linear: LD_PRELOAD for the kiosk's Chromium (s8-kiosk), so that the
 * buffers it hands to sway can be scanned out directly (TESTPLAN-SCANOUT.md).
 *
 * Chromium allocates its Wayland window buffers with
 * gbm_bo_create_with_modifiers(), passing every modifier the compositor
 * accepts. Panfrost then picks AFBC or its 16x16 tiled layout, which the
 * Exynos 8895 display DMA (channel G1, DisplayPort) cannot read, so sway
 * composites every frame on the GPU. Here the list is narrowed to LINEAR
 * when LINEAR is in it; if that allocation fails, the original list is used.
 *
 * Only allocations of at least S8_GBM_LINEAR_MIN_PIXELS (default 1, i.e.
 * all) are changed. S8_GBM_LINEAR_LOG=<file> appends one line per
 * allocation: size, format, how many modifiers were offered, the result.
 *
 * Build: gcc -O2 -Wall -shared -fPIC -o s8-gbm-linear.so s8-gbm-linear.c -ldl
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#define DRM_FORMAT_MOD_LINEAR	0ULL

struct gbm_device;
struct gbm_bo;

typedef struct gbm_bo *(*create_mods_fn)(struct gbm_device *, uint32_t,
					 uint32_t, uint32_t, const uint64_t *,
					 unsigned int);
typedef struct gbm_bo *(*create_mods2_fn)(struct gbm_device *, uint32_t,
					  uint32_t, uint32_t, const uint64_t *,
					  unsigned int, uint32_t);

static unsigned long min_pixels(void)
{
	const char *v = getenv("S8_GBM_LINEAR_MIN_PIXELS");

	return v ? strtoul(v, NULL, 0) : 1;
}

static void log_alloc(const char *fn, uint32_t w, uint32_t h, uint32_t fmt,
		      unsigned int count, const char *what, int ok)
{
	const char *path = getenv("S8_GBM_LINEAR_LOG");
	FILE *f;

	if (!path || !(f = fopen(path, "a")))
		return;
	fprintf(f, "%s %ux%u fmt %.4s, %u modifiers offered: %s%s\n", fn, w, h,
		(const char *)&fmt, count, what, ok ? "" : " FAILED");
	fclose(f);
}

static int has_linear(const uint64_t *mods, unsigned int count)
{
	for (unsigned int i = 0; i < count; i++)
		if (mods[i] == DRM_FORMAT_MOD_LINEAR)
			return 1;
	return 0;
}

static int wants_linear(uint32_t w, uint32_t h, const uint64_t *mods,
			unsigned int count)
{
	return count > 1 && has_linear(mods, count) &&
	       (unsigned long)w * h >= min_pixels();
}

struct gbm_bo *gbm_bo_create_with_modifiers(struct gbm_device *dev,
					    uint32_t w, uint32_t h,
					    uint32_t fmt, const uint64_t *mods,
					    unsigned int count)
{
	static create_mods_fn real;
	static const uint64_t linear = DRM_FORMAT_MOD_LINEAR;
	struct gbm_bo *bo;

	if (!real)
		real = (create_mods_fn)dlsym(RTLD_NEXT,
					     "gbm_bo_create_with_modifiers");
	if (!real)
		return NULL;

	if (wants_linear(w, h, mods, count)) {
		bo = real(dev, w, h, fmt, &linear, 1);
		log_alloc("v1", w, h, fmt, count, "LINEAR", !!bo);
		if (bo)
			return bo;
	}
	bo = real(dev, w, h, fmt, mods, count);
	log_alloc("v1", w, h, fmt, count, "as asked", !!bo);
	return bo;
}

struct gbm_bo *gbm_bo_create_with_modifiers2(struct gbm_device *dev,
					     uint32_t w, uint32_t h,
					     uint32_t fmt, const uint64_t *mods,
					     unsigned int count, uint32_t flags)
{
	static create_mods2_fn real;
	static const uint64_t linear = DRM_FORMAT_MOD_LINEAR;
	struct gbm_bo *bo;

	if (!real)
		real = (create_mods2_fn)dlsym(RTLD_NEXT,
					      "gbm_bo_create_with_modifiers2");
	if (!real)
		return NULL;

	if (wants_linear(w, h, mods, count)) {
		bo = real(dev, w, h, fmt, &linear, 1, flags);
		log_alloc("v2", w, h, fmt, count, "LINEAR", !!bo);
		if (bo)
			return bo;
	}
	bo = real(dev, w, h, fmt, mods, count, flags);
	log_alloc("v2", w, h, fmt, count, "as asked", !!bo);
	return bo;
}
