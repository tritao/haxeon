// Linux x86-64 experiment. Compile each layout separately so there is no
// representation switch in the measured loops. All roots and calls use Node *.
#define _GNU_SOURCE
#include <inttypes.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

typedef struct Node Node;
#ifdef SHIFT
typedef uint32_t Ref;
#define CAPACITY (UINT64_C(1) << (32 + SHIFT))
#else
typedef Node *Ref;
#endif

struct Node {
	const void *type;
#ifdef MERKLE
	bool has_hash, has_value;
	int32_t hash, value;
#endif
	Ref left, right;
};

_Static_assert(sizeof(void *) == 8, "64-bit host required");
#ifdef MERKLE
_Static_assert(sizeof(Node) == (sizeof(Ref) == 4 ? 32 : 40), "Merkle layout");
#else
_Static_assert(sizeof(Node) == (sizeof(Ref) == 4 ? 16 : 24), "binary layout");
#endif

static unsigned char *base;
static Node *nodes;
static size_t used, count;
static const char type_token;

static void require(bool ok, const char *why) {
	if (!ok) {
		fprintf(stderr, "%s\n", why);
		exit(1);
	}
}

static uint64_t now(void) {
	struct timespec t;
	require(clock_gettime(CLOCK_MONOTONIC, &t) == 0, "clock_gettime failed");
	return (uint64_t)t.tv_sec * 1000000000 + t.tv_nsec;
}

// Internal stores have already proved membership. Offset zero denotes null.
static inline Ref encode(Node *p) {
#ifdef SHIFT
	return p ? (uint32_t)(((unsigned char *)p - base) >> SHIFT) : 0;
#else
	return p;
#endif
}

static inline Node *decode(Ref r) {
#ifdef SHIFT
	return r ? (Node *)(base + ((size_t)r << SHIFT)) : NULL;
#else
	return r;
#endif
}

// A native caller passes full pointers. Check exact object starts before
// narrowing. A real allocator would need its page and live-block metadata.
static bool checked(Node *p, Ref *out) {
	uintptr_t delta = (uintptr_t)p - (uintptr_t)nodes;
	if (p && (delta >= used * sizeof(Node) || delta % sizeof(Node)))
		return false;
	*out = encode(p);
	return true;
}

static Node *build(unsigned depth) {
	Node *p = &nodes[used++];
	*p = (Node){.type = &type_token};
	if (depth) {
		p->left = encode(build(depth - 1));
		p->right = encode(build(depth - 1));
	}
#ifdef MERKLE
	else {
		p->has_value = true;
		p->value = 1;
	}
#endif
	return p;
}

#ifdef MERKLE
static void hash_tree(Node *p) {
	if (p->has_value) {
		p->hash = p->value;
	} else {
		Node *left = decode(p->left), *right = decode(p->right);
		hash_tree(left);
		hash_tree(right);
		p->hash = left->hash + right->hash;
	}
	p->has_hash = true;
}
#endif

static size_t visit(Node *p) {
#ifdef MERKLE
	require(p->has_hash, "missing hash");
	if (p->has_value)
		return p->hash == 1;
	Node *left = decode(p->left), *right = decode(p->right);
	require(p->hash == left->hash + right->hash, "bad hash");
#else
	if (!p->left || !p->right)
		return 1;
	Node *left = decode(p->left), *right = decode(p->right);
#endif
	return 1 + visit(left) + visit(right);
}

// Model a precise, single-threaded tracer with two known reference slots.
// Claim on push so aliases and cycles never enqueue an object twice.
static bool claim(Node *p, unsigned char *bits) {
	if (!p)
		return false;
	size_t index = p - nodes;
	unsigned char mask = 1u << (index & 7);
	if (bits[index >> 3] & mask)
		return false;
	bits[index >> 3] |= mask;
	return true;
}

static size_t trace(Node *root, Node **stack, unsigned char *bits) {
	size_t top = 0, marked = 0;
	memset(bits, 0, (count + 7) / 8);
	if (claim(root, bits))
		stack[top++] = root;
	while (top) {
		Node *p = stack[--top];
		marked++;
		Node *right = decode(p->right), *left = decode(p->left);
		if (claim(right, bits))
			stack[top++] = right;
		if (claim(left, bits))
			stack[top++] = left;
	}
	return marked;
}

// Shuffle links into one deterministic cycle. The second edge aliases the
// first. This tests pointer chasing with little spatial locality.
static void scatter(void) {
	uint32_t seed = 42;
	nodes[0].left = encode(nodes);
	for (size_t i = 1; i < count; ++i) {
		seed = seed * 1664525u + 1013904223u;
		Node *prev = &nodes[((uint64_t)seed * i) >> 32];
		nodes[i].left = prev->left;
		prev->left = encode(&nodes[i]);
	}
	for (size_t i = 0; i < count; ++i)
		nodes[i].right = nodes[i].left;
}

static void test_edges(Node *root, Node **stack, unsigned char *bits) {
	Ref r;
	require(checked(NULL, &r) && decode(r) == NULL, "null");
	require(checked(root, &r) && decode(r) == root, "first");
	require(checked(&nodes[count-1], &r) && decode(r) == &nodes[count-1], "last");
	require(!checked((Node *)base, &r) && !checked(nodes + count, &r), "outside heap");
	require(!checked((Node *)((unsigned char *)nodes + 8), &r), "interior pointer");
	Node foreign;
	require(!checked(&foreign, &r), "foreign pointer");
#ifdef SHIFT
	// Exercise the highest aligned offset without touching uncommitted memory.
	Node *high = (Node *)(base + CAPACITY - sizeof(Node));
	require(decode(encode(high)) == high, "offset overflow");
#endif
	require(trace(NULL, stack, bits) == 0, "null root");
	Ref left = root->left, right = root->right;
	root->left = root->right = encode(root);
	require(trace(root, stack, bits) == 1, "disconnected subtrees");
	root->left = left;
	root->right = right;
}

// Defined in a separate translation unit, with no view of the Node layout.
extern Node *native_call(Node *owner, Node *value);

int main(int argc, char **argv) {
	require(argc == 2, "expected tree depth");
	char *end;
	long depth = strtol(argv[1], &end, 10);
	require(!*end && depth >= 1 && depth <= 24, "depth must be 1..24");
	count = ((size_t)2 << depth) - 1;
	size_t page = (size_t)sysconf(_SC_PAGESIZE);
	size_t bytes = count * sizeof(Node);
	size_t mapped = page + ((bytes + page - 1) / page) * page;
#ifdef SHIFT
	require(mapped <= CAPACITY, "compressed heap exhausted");
	size_t reserve = CAPACITY;
#else
	size_t reserve = mapped;
#endif
	base = mmap(NULL, reserve, PROT_NONE, MAP_ANONYMOUS | MAP_PRIVATE, -1, 0);
	require(base != MAP_FAILED, "address reservation failed");
	nodes = (Node *)(base + page);
	require(mprotect(nodes, mapped - page, PROT_READ | PROT_WRITE) == 0, "commit failed");
	Node **stack = malloc(count * sizeof(*stack));
	unsigned char *bits = malloc((count + 7) / 8);
	require(stack && bits, "trace scratch allocation failed");

	// Touch the arena and validate the representation before timing reuse.
	Node *root = build(depth);
	test_edges(root, stack, bits);
	require(trace(root, stack, bits) == count, "initial reachability");
	used = 0;
	uint64_t t0 = now();
	root = build(depth);
	uint64_t t1 = now();
	require(used == count, "wrong allocation count");
#ifdef MERKLE
	hash_tree(root);
	require(root->hash == (1 << depth), "wrong root hash");
#endif
	require(visit(root) == count, "wrong node count");
	uint64_t t2 = now();
	require(trace(root, stack, bits) == count, "lost tree edges");
	uint64_t t3 = now();
	for (size_t i = 0; i < count; ++i) {
		Node *p = &nodes[i];
		Node *value = native_call(p, decode(p->left));
		require(checked(value, &p->left), "invalid native return");
	}
	uint64_t t4 = now();
	require(visit(root) == count, "native round trip");
	scatter();
	require(trace(root, stack, bits) == count, "cycle reachability");
	uint64_t t5 = now();
	Node *cursor = root;
	for (size_t i = 0; i < count; ++i)
		cursor = decode(cursor->left);
	uint64_t t6 = now();
	require(cursor == root, "cycle did not close");
	printf("%zu %zu %zu %" PRIu64 " %" PRIu64 " %" PRIu64 " %" PRIu64 " %" PRIu64 "\n",
		count, sizeof(Node), reserve, t1-t0, t2-t1, t3-t2, t4-t3, t6-t5);
	free(bits);
	free(stack);
	require(munmap(base, reserve) == 0, "unmap failed");
	return 0;
}
