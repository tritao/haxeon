// Keep the call opaque to the compiler, as with a separately built extension.
typedef struct Node Node;
Node *native_call(Node *owner, Node *value) {
	(void)owner;
	return value;
}
