/*
** Regions: objects made by copies of the process (tsc-lua).
**
** A copy of the process (fork) that has entered its region allocates only
** there. Regions are memory shared at the same address in every process, so
** the original can use the tables a copy made where they are: whatever they
** refer to is either in the region too or existed before the copy was made,
** at the same address. Only strings need work, since each is interned per
** process: adopting a table replaces the strings it reaches.
*/

#define lj_region_c
#define LUA_CORE

#include <stdlib.h>

#include "lj_obj.h"
#include "lj_gc.h"
#include "lj_err.h"
#include "lj_str.h"
#include "lj_tab.h"
#include "lj_state.h"
#include "lj_region.h"

uintptr_t lj_region_base;
size_t lj_region_size;
int lj_region_inside;

#define REGION_MAX	64
#define REGION_ALIGN	16
#define REGION_SMALL	1024	/* Blocks up to this size have exact bins. */
#define REGION_STEP	((size_t)1 << 21)

static size_t region_stride;

/* -- Allocator of a copy -------------------------------------------------- */

typedef struct FreeBlock { struct FreeBlock *next; } FreeBlock;

static struct {
  char *base, *top, *ready, *end;
  int (*commit)(void *p, size_t size);
  FreeBlock *small[REGION_SMALL/REGION_ALIGN+1];
  FreeBlock *large[64];		/* Bin n holds blocks of 2^n bytes and up. */
} own;

#define region_round(n)	(((n) + REGION_ALIGN-1) & ~(size_t)(REGION_ALIGN-1))

static void *region_malloc(size_t size)
{
  FreeBlock **bin, *b;
  char *p;
  size = region_round(size);
  if (size <= REGION_SMALL)
    bin = &own.small[size/REGION_ALIGN];
  else
    bin = &own.large[64 - __builtin_clzll((unsigned long long)size-1)];
  b = *bin;
  if (b) {
    *bin = b->next;
    return b;
  }
  p = own.top;
  if (size > (size_t)(own.end - p))
    return NULL;
  if (p + size > own.ready) {
    size_t need = (size_t)(p + size - own.ready);
    need = (need + REGION_STEP-1) & ~(REGION_STEP-1);
    if (need > (size_t)(own.end - own.ready))
      need = (size_t)(own.end - own.ready);
    if (own.commit && !own.commit(own.ready, need))
      return NULL;
    own.ready += need;
  }
  own.top = p + size;
  return p;
}

static void region_free(void *ptr, size_t size)
{
  FreeBlock **bin, *b = (FreeBlock *)ptr;
  /* What existed before the copy was made is left alone. */
  if (!lj_region_has(ptr))
    return;
  size = region_round(size);
  if (size <= REGION_SMALL)
    bin = &own.small[size/REGION_ALIGN];
  else
    bin = &own.large[63 - __builtin_clzll((unsigned long long)size)];
  b->next = *bin;
  *bin = b;
}

static void *region_allocf(void *ud, void *ptr, size_t osize, size_t nsize)
{
  void *p;
  UNUSED(ud);
  if (nsize == 0) {
    if (ptr) region_free(ptr, osize);
    return NULL;
  }
  if (ptr && lj_region_has(ptr) && region_round(osize) == region_round(nsize))
    return ptr;
  p = region_malloc(nsize);
  if (p && ptr) {
    memcpy(p, ptr, osize < nsize ? osize : nsize);
    region_free(ptr, osize);
  }
  return p;
}

/* -- Adopting tables ------------------------------------------------------ */

static struct {
  GCstr **str;		/* This process's string for each string of a copy. */
  size_t size;
} forward[REGION_MAX];

typedef struct Adopt {
  lua_State *L;
  GCtab **stack;	/* Tables still to look at. */
  size_t n, size;
  size_t bytes;
  const char *err;
} Adopt;

static GCstr *adopt_str(Adopt *ad, GCstr *s)
{
  int r = (int)(((uintptr_t)s - lj_region_base) / region_stride);
  size_t i = (size_t)s->sid;  /* Counts from zero in a copy. */
  GCstr *t;
  if (i >= forward[r].size) {
    size_t n = forward[r].size ? forward[r].size : 4096;
    GCstr **v;
    while (n <= i) n <<= 1;
    v = (GCstr **)realloc(forward[r].str, n*sizeof(GCstr *));
    if (!v) lj_err_mem(ad->L);
    memset(v + forward[r].size, 0, (n - forward[r].size)*sizeof(GCstr *));
    forward[r].str = v;
    forward[r].size = n;
  }
  t = forward[r].str[i];
  if (!t) {
    t = lj_str_new(ad->L, strdata(s), s->len);
    t->marked &= (uint8_t)~LJ_GC_WHITES;  /* Old, like everything adopted. */
    forward[r].str[i] = t;
  }
  return t;
}

static void adopt_push(Adopt *ad, GCtab *t)
{
  if (isblack(obj2gco(t)))
    return;
  t->marked = (uint8_t)((t->marked & ~LJ_GC_COLORS) | LJ_GC_BLACK);
  if (ad->n == ad->size) {
    size_t n = ad->size ? ad->size*2 : 1024;
    GCtab **v = (GCtab **)realloc(ad->stack, n*sizeof(GCtab *));
    if (!v) { ad->err = "not enough memory"; return; }
    ad->stack = v;
    ad->size = n;
  }
  ad->stack[ad->n++] = t;
}

/* Returns whether the value was a string that had to be replaced. */
static LJ_AINLINE int adopt_tv(Adopt *ad, TValue *o)
{
  GCobj *gco;
  if (!tvisgcv(o)) return 0;
  gco = gcV(o);
  if (!lj_region_has(gco)) return 0;
  if (tvisstr(o)) {
    setstrV(ad->L, o, adopt_str(ad, gco2str(gco)));
    return 1;
  } else if (tvistab(o)) {
    adopt_push(ad, gco2tab(gco));
  } else if (tviscdata(o)) {
    gco->gch.marked &= (uint8_t)~LJ_GC_COLORS;
  } else {
    ad->err = lj_typename(o);
  }
  return 0;
}

static void adopt_tab(Adopt *ad, GCtab *t)
{
  GCtab *mt = tabref(t->metatable);
  MSize i;
  if (mt && lj_region_has(mt)) {
    ad->err = "metatable";
    return;
  }
  ad->bytes += sizeof(GCtab);
  if (t->asize) {
    TValue *array = tvref(t->array);
    for (i = 0; i < t->asize; i++)
      adopt_tv(ad, &array[i]);
    ad->bytes += t->asize*sizeof(TValue);
  }
  if (t->hmask) {
    Node *node = noderef(t->node);
    int moved = 0;
    for (i = 0; i <= t->hmask; i++) {
      Node *n = &node[i];
      if (tvisnil(&n->val)) continue;
      moved |= adopt_tv(ad, &n->key);
      adopt_tv(ad, &n->val);
    }
    ad->bytes += (t->hmask+1)*sizeof(Node);
    if (moved)  /* A string's place depends on its id. */
      lj_tab_rechain(ad->L, t);
  }
}

/* -- API ------------------------------------------------------------------ */

/* Sets the memory of all regions, before any copy of the process is made. */
LUA_API void lua_regionset(lua_State *L, void *base, size_t stride, int count)
{
  lj_region_base = (uintptr_t)base;
  lj_region_size = stride*(size_t)count;
  region_stride = stride;
  UNUSED(L);
}

/* In a copy: allocate in region i from here on, and never collect. */
LUA_API void lua_regionenter(lua_State *L, int i, int (*commit)(void *, size_t))
{
  global_State *g = G(L);
  own.base = own.top = own.ready = (char *)lj_region_base + region_stride*(size_t)i;
  own.end = own.base + region_stride;
  own.commit = commit;
  g->allocf = region_allocf;
  g->allocd = NULL;
  g->str.id = 0;
  lj_region_inside = 1;
  g->gc.young = 0;
  g->gc.threshold = LJ_MAX_MEM;
}

/* In a copy: how much of its region it has used. */
LUA_API size_t lua_regionused(lua_State *L)
{
  UNUSED(L);
  return (size_t)(own.top - own.base);
}

/*
** Pushes a table made by a copy and returns 1, or pushes what stood in the
** way and returns 0: a kind of object that cannot be shared.
*/
LUA_API int lua_regionadopt(lua_State *L, const void *root)
{
  Adopt ad;
  GCtab *t = (GCtab *)root;
  memset(&ad, 0, sizeof(ad));
  ad.L = L;
  adopt_push(&ad, t);
  while (ad.n && !ad.err)
    adopt_tab(&ad, ad.stack[--ad.n]);
  free(ad.stack);
  if (ad.err) {
    lua_pushstring(L, ad.err);
    return 0;
  }
  G(L)->gc.total += ad.bytes;
  settabV(L, L->top, t);
  incr_top(L);
  return 1;
}

/* Every copy is done: forget which strings replaced theirs. */
LUA_API void lua_regiondone(lua_State *L)
{
  int i;
  UNUSED(L);
  for (i = 0; i < REGION_MAX; i++) {
    free(forward[i].str);
    forward[i].str = NULL;
    forward[i].size = 0;
  }
}
