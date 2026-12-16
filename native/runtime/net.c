#include "runtime.h"

/*
	Sockets for std.net (ADR 0007 section 11): TCP streams and listeners and UDP sockets over IPv4 and IPv6, with BSD sockets
	(Winsock on Windows). An address crosses to Haxe as REALTIME_NET_ADDRESS bytes: the family (4 or 6) as a 32-bit integer,
	the port as another, and the 16 address bytes (an IPv4 address in the first 4). A failure is recorded on its thread, read
	back as what opening failed with (std.net.NetError's case, `__net_error`) or what a stream failed with (std.io.IoError's,
	`__net_stream_error`), with the system's code and message.
*/
#ifdef HL_WIN
typedef SOCKET realtime_net_fd;
#define REALTIME_NET_INVALID INVALID_SOCKET
#define realtime_net_close_fd closesocket
#define realtime_net_last_error() WSAGetLastError()
#define realtime_net_poll WSAPoll
#else
#include <sys/socket.h>
#include <sys/types.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <netdb.h>
#include <poll.h>
#include <fcntl.h>
#include <unistd.h>
typedef int realtime_net_fd;
#define REALTIME_NET_INVALID (-1)
#define realtime_net_close_fd close
#define realtime_net_last_error() errno
#include <time.h>

/* poll, waiting again for the rest of the time when a signal (a profiler's sample, a child's exit) interrupts it: an
   interrupted wait is not a failure, as HashLink's select treats it. */
static int realtime_net_poll( struct pollfd *wanted, unsigned count, int milliseconds ) {
	struct timespec start;
	clock_gettime(CLOCK_MONOTONIC,&start);
	int left = milliseconds;
	while( true ) {
		int ready = poll(wanted,(nfds_t)count,left);
		if( ready >= 0 || errno != EINTR ) return ready;
		if( milliseconds > 0 ) {
			struct timespec now;
			clock_gettime(CLOCK_MONOTONIC,&now);
			long long spent = (long long)(now.tv_sec - start.tv_sec) * 1000 + (now.tv_nsec - start.tv_nsec) / 1000000;
			if( spent >= milliseconds ) return 0;
			left = milliseconds - (int)spent;
		}
	}
}
#endif

#define REALTIME_NET_ADDRESS 24

/* What opening failed with: std.net.NetError's cases, in their order. */
enum {
	REALTIME_NET_NOT_FOUND,
	REALTIME_NET_REFUSED,
	REALTIME_NET_UNREACHABLE,
	REALTIME_NET_IN_USE,
	REALTIME_NET_NOT_AVAILABLE,
	REALTIME_NET_DENIED,
	REALTIME_NET_TIMED_OUT,
	REALTIME_NET_UNSUPPORTED,
	REALTIME_NET_IO
};

#ifdef HL_WIN
static __declspec(thread) int realtime_net_kind;
static __declspec(thread) int realtime_net_code;
static __declspec(thread) bool realtime_net_resolving;
#else
static _Thread_local int realtime_net_kind;
static _Thread_local int realtime_net_code;
/* Whether the code is getaddrinfo's (gai_strerror), not errno. */
static _Thread_local bool realtime_net_resolving;
#endif

/* A socket as std.net holds it: closed when it is, or when it is collected. */
typedef struct {
	void (*finalize)( void * );
	realtime_net_fd fd;
	bool open;
} realtime_net_socket;

static int realtime_net_kind_of( int error ) {
#ifdef HL_WIN
	switch( error ) {
	case WSAECONNREFUSED: return REALTIME_NET_REFUSED;
	case WSAENETUNREACH: case WSAEHOSTUNREACH: case WSAENETDOWN: return REALTIME_NET_UNREACHABLE;
	case WSAEADDRINUSE: return REALTIME_NET_IN_USE;
	case WSAEADDRNOTAVAIL: return REALTIME_NET_NOT_AVAILABLE;
	case WSAEACCES: return REALTIME_NET_DENIED;
	case WSAETIMEDOUT: return REALTIME_NET_TIMED_OUT;
	case WSAEAFNOSUPPORT: case WSAEPROTONOSUPPORT: case WSAEOPNOTSUPP: return REALTIME_NET_UNSUPPORTED;
	default: return REALTIME_NET_IO;
	}
#else
	switch( error ) {
	case ECONNREFUSED: return REALTIME_NET_REFUSED;
	case ENETUNREACH: case EHOSTUNREACH: case ENETDOWN: return REALTIME_NET_UNREACHABLE;
	case EADDRINUSE: return REALTIME_NET_IN_USE;
	case EADDRNOTAVAIL: return REALTIME_NET_NOT_AVAILABLE;
	case EACCES: case EPERM: return REALTIME_NET_DENIED;
	case ETIMEDOUT: return REALTIME_NET_TIMED_OUT;
	case EAFNOSUPPORT: case EPROTONOSUPPORT: case EOPNOTSUPP: return REALTIME_NET_UNSUPPORTED;
	default: return REALTIME_NET_IO;
	}
#endif
}

static bool realtime_net_fail_with( int error ) {
	realtime_net_resolving = false;
	realtime_net_code = error;
	realtime_net_kind = realtime_net_kind_of(error);
	return false;
}

static bool realtime_net_fail( void ) {
	return realtime_net_fail_with(realtime_net_last_error());
}

static bool realtime_net_fail_kind( int kind, int code ) {
	realtime_net_resolving = false;
	realtime_net_kind = kind;
	realtime_net_code = code;
	return false;
}

HL_PRIM int HL_NAME(__net_error)( void ) { return realtime_net_kind; }
DEFINE_PRIM(_I32,__net_error,_NO_ARG);

HL_PRIM int HL_NAME(__net_error_code)( void ) { return realtime_net_code; }
DEFINE_PRIM(_I32,__net_error_code,_NO_ARG);

/* The last failure as a stream's: std.io.IoError's case (REALTIME_IO_*, as files have them). */
HL_PRIM int HL_NAME(__net_stream_error)( void ) {
	int error = realtime_net_code;
#ifdef HL_WIN
	if( error == WSAECONNRESET || error == WSAECONNABORTED || error == WSAESHUTDOWN || error == WSAENOTCONN )
		return REALTIME_IO_CLOSED;
	if( error == WSAETIMEDOUT || error == WSAEWOULDBLOCK ) return REALTIME_IO_TIMED_OUT;
	if( error == WSAEOPNOTSUPP ) return REALTIME_IO_UNSUPPORTED;
#else
	if( error == EPIPE || error == ECONNRESET || error == ENOTCONN || error == ESHUTDOWN || error == ECONNABORTED )
		return REALTIME_IO_CLOSED;
	if( error == ETIMEDOUT || error == EAGAIN || error == EWOULDBLOCK ) return REALTIME_IO_TIMED_OUT;
	if( error == EOPNOTSUPP ) return REALTIME_IO_UNSUPPORTED;
#endif
	return REALTIME_IO_OTHER;
}
DEFINE_PRIM(_I32,__net_stream_error,_NO_ARG);

/* The system's description of the last failure. */
HL_PRIM vstring *HL_NAME(__net_error_message)( void ) {
	if( realtime_net_resolving ) return realtime_string_from_utf8(gai_strerror(realtime_net_code));
#ifdef HL_WIN
	wchar_t *wide = NULL;
	DWORD length = FormatMessageW(FORMAT_MESSAGE_ALLOCATE_BUFFER | FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS,
		NULL,(DWORD)realtime_net_code,0,(LPWSTR)&wide,0,NULL);
	if( length == 0 || wide == NULL ) return realtime_string_from_utf8("unknown error");
	while( length > 0 && (wide[length - 1] == L'\r' || wide[length - 1] == L'\n' || wide[length - 1] == L'.') )
		wide[--length] = 0;
	vstring *result = realtime_string_of_ustr((const uchar *)wide);
	LocalFree(wide);
	return result;
#else
	return realtime_string_from_utf8(strerror(realtime_net_code));
#endif
}
DEFINE_PRIM(_STRING,__net_error_message,_NO_ARG);

static void realtime_net_socket_finalize( void *value ) {
	realtime_net_socket *socket = (realtime_net_socket *)value;
	if( socket->open ) realtime_net_close_fd(socket->fd);
	socket->open = false;
}

static realtime_net_socket *realtime_net_wrap( realtime_net_fd fd ) {
	realtime_net_socket *socket = (realtime_net_socket *)hl_gc_alloc_finalizer(sizeof(realtime_net_socket));
	socket->finalize = realtime_net_socket_finalize;
	socket->fd = fd;
	socket->open = true;
	return socket;
}

static realtime_net_fd realtime_net_live( realtime_net_socket *socket ) {
	if( socket == NULL || !socket->open ) hl_error("std.net: the socket is closed");
	return socket->fd;
}

/* `address` (REALTIME_NET_ADDRESS bytes) as a sockaddr in `out`: its length, or 0 for a family that is neither 4 nor 6. */
static socklen_t realtime_net_sockaddr( realtime_bytes *address, struct sockaddr_storage *out ) {
	if( address == NULL || address->length < REALTIME_NET_ADDRESS ) hl_error("std.net: a malformed address");
	int family, port;
	memcpy(&family,address->data,4);
	memcpy(&port,address->data + 4,4);
	memset(out,0,sizeof(*out));
	if( family == 4 ) {
		struct sockaddr_in *v4 = (struct sockaddr_in *)out;
		v4->sin_family = AF_INET;
		v4->sin_port = htons((unsigned short)port);
		memcpy(&v4->sin_addr,address->data + 8,4);
		return (socklen_t)sizeof(*v4);
	}
	if( family == 6 ) {
		struct sockaddr_in6 *v6 = (struct sockaddr_in6 *)out;
		v6->sin6_family = AF_INET6;
		v6->sin6_port = htons((unsigned short)port);
		memcpy(&v6->sin6_addr,address->data + 8,16);
		return (socklen_t)sizeof(*v6);
	}
	return 0;
}

/* `from` written into `out` (REALTIME_NET_ADDRESS bytes, from `at`): whether it was IPv4 or IPv6. */
static bool realtime_net_write_address( const struct sockaddr *from, unsigned char *out ) {
	int family, port;
	memset(out,0,REALTIME_NET_ADDRESS);
	if( from->sa_family == AF_INET ) {
		const struct sockaddr_in *v4 = (const struct sockaddr_in *)from;
		family = 4;
		port = ntohs(v4->sin_port);
		memcpy(out + 8,&v4->sin_addr,4);
	} else if( from->sa_family == AF_INET6 ) {
		const struct sockaddr_in6 *v6 = (const struct sockaddr_in6 *)from;
		family = 6;
		port = ntohs(v6->sin6_port);
		memcpy(out + 8,&v6->sin6_addr,16);
	} else return false;
	memcpy(out,&family,4);
	memcpy(out + 4,&port,4);
	return true;
}

static void realtime_net_no_sigpipe( realtime_net_fd fd ) {
#if defined(SO_NOSIGPIPE)
	int on = 1;
	setsockopt(fd,SOL_SOCKET,SO_NOSIGPIPE,&on,sizeof(on));
#else
	(void)fd;
#endif
}

#if defined(MSG_NOSIGNAL)
#define REALTIME_NET_SEND_FLAGS MSG_NOSIGNAL
#else
#define REALTIME_NET_SEND_FLAGS 0
#endif

static bool realtime_net_set_blocking( realtime_net_fd fd, bool blocking ) {
#ifdef HL_WIN
	u_long mode = blocking ? 0 : 1;
	return ioctlsocket(fd,FIONBIO,&mode) == 0;
#else
	int flags = fcntl(fd,F_GETFL,0);
	if( flags < 0 ) return false;
	return fcntl(fd,F_SETFL,blocking ? (flags & ~O_NONBLOCK) : (flags | O_NONBLOCK)) == 0;
#endif
}

/* Starts Winsock once; other systems need nothing. */
static void realtime_net_init( void ) {
#ifdef HL_WIN
	static volatile LONG started = 0;
	if( InterlockedCompareExchange(&started,1,0) == 0 ) {
		WSADATA data;
		WSAStartup(MAKEWORD(2,2),&data);
	}
#endif
}

static realtime_net_fd realtime_net_open( int family, int type ) {
	realtime_net_init();
	realtime_net_fd fd = socket(family,type,0);
	if( fd == REALTIME_NET_INVALID ) {
		realtime_net_fail();
		return REALTIME_NET_INVALID;
	}
	realtime_net_no_sigpipe(fd);
	return fd;
}

/* The address `text` spells (IPv4 dotted or IPv6), its family and bytes into `out` (port 0), or false. */
HL_PRIM bool HL_NAME(__net_parse_address)( vstring *text, realtime_bytes *out ) {
	if( out == NULL || out->length < REALTIME_NET_ADDRESS ) hl_error("std.net: a malformed address");
	realtime_net_init();
	char *utf8 = realtime_utf8_copy(text);
	unsigned char raw[16];
	int family = 0;
	if( inet_pton(AF_INET,utf8,raw) == 1 ) family = 4;
	else if( inet_pton(AF_INET6,utf8,raw) == 1 ) family = 6;
	free(utf8);
	if( family == 0 ) return false;
	int port = 0;
	memset(out->data,0,REALTIME_NET_ADDRESS);
	memcpy(out->data,&family,4);
	memcpy(out->data + 4,&port,4);
	memcpy(out->data + 8,raw,family == 4 ? 4 : 16);
	return true;
}
DEFINE_PRIM(_BOOL,__net_parse_address,_STRING _ABSTRACT(realtime_bytes));

/* The address in `address` (REALTIME_NET_ADDRESS bytes) as text: dotted for IPv4, RFC 5952's form for IPv6. */
HL_PRIM vstring *HL_NAME(__net_format_address)( realtime_bytes *address ) {
	if( address == NULL || address->length < REALTIME_NET_ADDRESS ) hl_error("std.net: a malformed address");
	realtime_net_init();
	int family;
	memcpy(&family,address->data,4);
	char text[64];
	if( inet_ntop(family == 4 ? AF_INET : AF_INET6,address->data + 8,text,sizeof(text)) == NULL ) return NULL;
	return realtime_string_from_utf8(text);
}
DEFINE_PRIM(_STRING,__net_format_address,_ABSTRACT(realtime_bytes));

/* Every address `name` resolves to, REALTIME_NET_ADDRESS bytes each, or null. */
HL_PRIM realtime_bytes *HL_NAME(__net_resolve)( vstring *name ) {
	realtime_net_init();
	char *utf8 = realtime_utf8_copy(name);
	struct addrinfo hints, *found = NULL;
	memset(&hints,0,sizeof(hints));
	hints.ai_family = AF_UNSPEC;
	hints.ai_socktype = SOCK_STREAM;
	hl_blocking(true);
	int status = getaddrinfo(utf8,NULL,&hints,&found);
	hl_blocking(false);
	free(utf8);
	if( status != 0 ) {
		realtime_net_resolving = true;
		realtime_net_code = status;
		realtime_net_kind = status == EAI_NONAME
#ifdef EAI_NODATA
			|| status == EAI_NODATA
#endif
			? REALTIME_NET_NOT_FOUND : REALTIME_NET_IO;
		return NULL;
	}
	int count = 0;
	for( struct addrinfo *entry = found; entry != NULL; entry = entry->ai_next )
		if( entry->ai_family == AF_INET || entry->ai_family == AF_INET6 ) count++;
	realtime_bytes *result = realtime_bytes_make(count * REALTIME_NET_ADDRESS);
	int at = 0;
	for( struct addrinfo *entry = found; entry != NULL; entry = entry->ai_next )
		if( realtime_net_write_address(entry->ai_addr,result->data + at) ) at += REALTIME_NET_ADDRESS;
	freeaddrinfo(found);
	return result;
}
DEFINE_PRIM(_ABSTRACT(realtime_bytes),__net_resolve,_STRING);

/* Connects `fd` to `target`, waiting up to `milliseconds` (negative: as the descriptor's mode and the system do). */
static bool realtime_net_connect_fd( realtime_net_fd fd, struct sockaddr *target, socklen_t length, int milliseconds ) {
	hl_blocking(true);
	bool connected;
	if( milliseconds < 0 )
		connected = connect(fd,target,length) == 0 || realtime_net_fail();
	else {
		connected = false;
		if( !realtime_net_set_blocking(fd,false) ) realtime_net_fail();
		else if( connect(fd,target,length) == 0 ) connected = true;
		else {
			int error = realtime_net_last_error();
#ifdef HL_WIN
			bool pending = error == WSAEWOULDBLOCK;
#else
			bool pending = error == EINPROGRESS;
#endif
			if( !pending ) realtime_net_fail_with(error);
			else {
				struct pollfd wanted;
				wanted.fd = fd;
				wanted.events = POLLOUT;
				wanted.revents = 0;
				int ready = realtime_net_poll(&wanted,1,milliseconds);
				if( ready < 0 ) realtime_net_fail();
				else if( ready == 0 ) realtime_net_fail_kind(REALTIME_NET_TIMED_OUT,0);
				else {
					int status = 0;
					socklen_t size = sizeof(status);
					if( getsockopt(fd,SOL_SOCKET,SO_ERROR,(char *)&status,&size) != 0 ) realtime_net_fail();
					else if( status != 0 ) realtime_net_fail_with(status);
					else connected = true;
				}
			}
		}
		if( connected && !realtime_net_set_blocking(fd,true) ) connected = realtime_net_fail();
	}
	hl_blocking(false);
	return connected;
}

/* Binds `fd` to `local`; a stream socket may bind again at once to a port a listener just left (not on Windows, where the
   option would let another process take it). */
static bool realtime_net_bind_fd( realtime_net_fd fd, struct sockaddr *local, socklen_t length, bool stream ) {
#ifndef HL_WIN
	if( stream ) {
		int on = 1;
		setsockopt(fd,SOL_SOCKET,SO_REUSEADDR,&on,sizeof(on));
	}
#else
	(void)stream;
#endif
	return bind(fd,local,length) == 0 || realtime_net_fail();
}

static void realtime_net_no_delay( realtime_net_fd fd, bool on ) {
	int value = on ? 1 : 0;
	setsockopt(fd,IPPROTO_TCP,TCP_NODELAY,(const char *)&value,sizeof(value));
}

/* A new socket of `family` (4 or 6), TCP (`stream`) or UDP, not yet bound or connected, or null. */
HL_PRIM realtime_net_socket *HL_NAME(__net_open)( int family, bool stream ) {
	if( family != 4 && family != 6 ) { realtime_net_fail_kind(REALTIME_NET_UNSUPPORTED,0); return NULL; }
	realtime_net_fd fd = realtime_net_open(family == 4 ? AF_INET : AF_INET6,stream ? SOCK_STREAM : SOCK_DGRAM);
	return fd == REALTIME_NET_INVALID ? NULL : realtime_net_wrap(fd);
}
DEFINE_PRIM(_ABSTRACT(realtime_net_socket),__net_open,_I32 _BOOL);

/* Connects a TCP socket to `address`, waiting up to `milliseconds` (negative: as its mode and the system do), or false. */
HL_PRIM bool HL_NAME(__net_connect_socket)( realtime_net_socket *socket, realtime_bytes *address, int milliseconds ) {
	realtime_net_fd fd = realtime_net_live(socket);
	struct sockaddr_storage target;
	socklen_t length = realtime_net_sockaddr(address,&target);
	if( length == 0 ) return realtime_net_fail_kind(REALTIME_NET_UNSUPPORTED,0);
	if( !realtime_net_connect_fd(fd,(struct sockaddr *)&target,length,milliseconds) ) return false;
	realtime_net_no_delay(fd,true);
	return true;
}
DEFINE_PRIM(_BOOL,__net_connect_socket,_ABSTRACT(realtime_net_socket) _ABSTRACT(realtime_bytes) _I32);

/* Binds a socket to `address`, or false. */
HL_PRIM bool HL_NAME(__net_bind_socket)( realtime_net_socket *socket, realtime_bytes *address, bool stream ) {
	realtime_net_fd fd = realtime_net_live(socket);
	struct sockaddr_storage local;
	socklen_t length = realtime_net_sockaddr(address,&local);
	if( length == 0 ) return realtime_net_fail_kind(REALTIME_NET_UNSUPPORTED,0);
	return realtime_net_bind_fd(fd,(struct sockaddr *)&local,length,stream);
}
DEFINE_PRIM(_BOOL,__net_bind_socket,_ABSTRACT(realtime_net_socket) _ABSTRACT(realtime_bytes) _BOOL);

/* Makes a bound TCP socket listen, holding up to `backlog` connections not yet accepted, or false. */
HL_PRIM bool HL_NAME(__net_listen)( realtime_net_socket *socket, int backlog ) {
	return listen(realtime_net_live(socket),backlog) == 0 || realtime_net_fail();
}
DEFINE_PRIM(_BOOL,__net_listen,_ABSTRACT(realtime_net_socket) _I32);

/* A TCP connection to `address`, waiting up to `milliseconds` (negative: as long as the system does), or null. */
HL_PRIM realtime_net_socket *HL_NAME(__net_connect)( realtime_bytes *address, int milliseconds ) {
	struct sockaddr_storage target;
	socklen_t length = realtime_net_sockaddr(address,&target);
	if( length == 0 ) { realtime_net_fail_kind(REALTIME_NET_UNSUPPORTED,0); return NULL; }
	realtime_net_fd fd = realtime_net_open(target.ss_family,SOCK_STREAM);
	if( fd == REALTIME_NET_INVALID ) return NULL;
	if( !realtime_net_connect_fd(fd,(struct sockaddr *)&target,length,milliseconds) ) {
		realtime_net_close_fd(fd);
		return NULL;
	}
	realtime_net_no_delay(fd,true);
	return realtime_net_wrap(fd);
}
DEFINE_PRIM(_ABSTRACT(realtime_net_socket),__net_connect,_ABSTRACT(realtime_bytes) _I32);

/* A socket bound to `address`, listening for TCP connections (`stream`) or taking UDP datagrams, or null. */
HL_PRIM realtime_net_socket *HL_NAME(__net_bind)( realtime_bytes *address, bool stream, int backlog ) {
	struct sockaddr_storage local;
	socklen_t length = realtime_net_sockaddr(address,&local);
	if( length == 0 ) { realtime_net_fail_kind(REALTIME_NET_UNSUPPORTED,0); return NULL; }
	realtime_net_fd fd = realtime_net_open(local.ss_family,stream ? SOCK_STREAM : SOCK_DGRAM);
	if( fd == REALTIME_NET_INVALID ) return NULL;
	if( !realtime_net_bind_fd(fd,(struct sockaddr *)&local,length,stream)
		|| (stream && listen(fd,backlog) != 0 && !realtime_net_fail()) ) {
		realtime_net_close_fd(fd);
		return NULL;
	}
	return realtime_net_wrap(fd);
}
DEFINE_PRIM(_ABSTRACT(realtime_net_socket),__net_bind,_ABSTRACT(realtime_bytes) _BOOL _I32);

/* Whether reads, writes, connects and accepts wait: without, one that would wait fails as timed out (EWOULDBLOCK). */
HL_PRIM bool HL_NAME(__net_set_blocking)( realtime_net_socket *socket, bool blocking ) {
	return realtime_net_set_blocking(realtime_net_live(socket),blocking) || realtime_net_fail();
}
DEFINE_PRIM(_BOOL,__net_set_blocking,_ABSTRACT(realtime_net_socket) _BOOL);

/* Whether a TCP socket sends small writes at once (TCP_NODELAY), or false. */
HL_PRIM bool HL_NAME(__net_set_no_delay)( realtime_net_socket *socket, bool on ) {
	realtime_net_fd fd = realtime_net_live(socket);
	int value = on ? 1 : 0;
	return setsockopt(fd,IPPROTO_TCP,TCP_NODELAY,(const char *)&value,sizeof(value)) == 0 || realtime_net_fail();
}
DEFINE_PRIM(_BOOL,__net_set_no_delay,_ABSTRACT(realtime_net_socket) _BOOL);

/* Keeps, in each array, the sockets ready to read, to write, or with an exceptional condition, ready ones first and then
   a null, waiting up to `milliseconds` (negative: until one is); false when the wait itself failed. */
HL_PRIM bool HL_NAME(__net_poll)( varray *read, varray *write, varray *others, int milliseconds ) {
	varray *lists[3] = { read, write, others };
#ifdef HL_WIN
	/* Winsock's WSAPoll does not take POLLPRI: no exceptional condition is reported there. */
	short events[3] = { POLLIN, POLLOUT, 0 };
#else
	short events[3] = { POLLIN, POLLOUT, POLLPRI };
#endif
	int total = 0;
	for( int list = 0; list < 3; list++ ) if( lists[list] != NULL ) total += lists[list]->size;
	struct pollfd *wanted = total == 0 ? NULL : (struct pollfd *)calloc((size_t)total,sizeof(struct pollfd));
	if( total > 0 && wanted == NULL ) hl_error("std.net: could not allocate a poll");
	int at = 0;
	for( int list = 0; list < 3; list++ ) {
		if( lists[list] == NULL ) continue;
		realtime_net_socket **sockets = hl_aptr(lists[list],realtime_net_socket *);
		for( int index = 0; index < lists[list]->size; index++, at++ ) {
			realtime_net_socket *socket = sockets[index];
			wanted[at].fd = socket != NULL && socket->open ? socket->fd : REALTIME_NET_INVALID;
			wanted[at].events = events[list];
			wanted[at].revents = 0;
		}
	}
	hl_blocking(true);
	int ready = total == 0 ? 0 : realtime_net_poll(wanted,(unsigned)total,milliseconds);
	hl_blocking(false);
	if( ready < 0 ) { free(wanted); return realtime_net_fail(); }
	at = 0;
	for( int list = 0; list < 3; list++ ) {
		if( lists[list] == NULL ) continue;
		realtime_net_socket **sockets = hl_aptr(lists[list],realtime_net_socket *);
		int kept = 0, size = lists[list]->size;
		for( int index = 0; index < size; index++, at++ ) {
			short happened = wanted[at].revents;
			bool hit = list == 2 ? events[2] != 0 && (happened & events[2]) != 0
				: (happened & (events[list] | POLLHUP | POLLERR)) != 0;
			if( hit && wanted[at].fd != REALTIME_NET_INVALID ) sockets[kept++] = sockets[index];
		}
		if( kept < size ) sockets[kept] = NULL;
	}
	free(wanted);
	return true;
}
DEFINE_PRIM(_BOOL,__net_poll,_ARR _ARR _ARR _I32);

/* The name `address` (REALTIME_NET_ADDRESS bytes) resolves back to, or null. */
HL_PRIM vstring *HL_NAME(__net_reverse)( realtime_bytes *address ) {
	struct sockaddr_storage target;
	socklen_t length = realtime_net_sockaddr(address,&target);
	if( length == 0 ) { realtime_net_fail_kind(REALTIME_NET_UNSUPPORTED,0); return NULL; }
	realtime_net_init();
	char name[1025];
	hl_blocking(true);
	int status = getnameinfo((struct sockaddr *)&target,length,name,sizeof(name),NULL,0,NI_NAMEREQD);
	hl_blocking(false);
	if( status != 0 ) {
		realtime_net_resolving = true;
		realtime_net_code = status;
		realtime_net_kind = status == EAI_NONAME ? REALTIME_NET_NOT_FOUND : REALTIME_NET_IO;
		return NULL;
	}
	return realtime_string_from_utf8(name);
}
DEFINE_PRIM(_STRING,__net_reverse,_ABSTRACT(realtime_bytes));

/* The name of the machine running the program, or null. */
HL_PRIM vstring *HL_NAME(__net_host_name)( void ) {
	realtime_net_init();
	char name[256];
	if( gethostname(name,sizeof(name)) != 0 ) { realtime_net_fail(); return NULL; }
	name[sizeof(name) - 1] = 0;
	return realtime_string_from_utf8(name);
}
DEFINE_PRIM(_STRING,__net_host_name,_NO_ARG);

/* The next connection to a listener, waiting for one, or null. */
HL_PRIM realtime_net_socket *HL_NAME(__net_accept)( realtime_net_socket *listener ) {
	realtime_net_fd fd = realtime_net_live(listener);
	realtime_net_fd accepted;
	hl_blocking(true);
	do {
		accepted = accept(fd,NULL,NULL);
	} while( accepted == REALTIME_NET_INVALID
#if !defined(_WIN32)
		&& errno == EINTR
#endif
	);
	hl_blocking(false);
	if( accepted == REALTIME_NET_INVALID ) { realtime_net_fail(); return NULL; }
	realtime_net_no_sigpipe(accepted);
	int on = 1;
	setsockopt(accepted,IPPROTO_TCP,TCP_NODELAY,(const char *)&on,sizeof(on));
	return realtime_net_wrap(accepted);
}
DEFINE_PRIM(_ABSTRACT(realtime_net_socket),__net_accept,_ABSTRACT(realtime_net_socket));

/* Up to `length` bytes into `buffer` at `offset`: how many, 0 at the end, -1 on failure. */
HL_PRIM int HL_NAME(__net_receive)( realtime_net_socket *socket, realtime_bytes *buffer, int offset, int length ) {
	realtime_net_fd fd = realtime_net_live(socket);
	if( offset < 0 || length < 0 || offset > buffer->length - length ) hl_error("std.net: receive outside the buffer");
	int got;
	hl_blocking(true);
	do {
		got = (int)recv(fd,(char *)buffer->data + offset,length,0);
	} while( got < 0
#if !defined(_WIN32)
		&& errno == EINTR
#endif
	);
	hl_blocking(false);
	if( got < 0 ) { realtime_net_fail(); return -1; }
	return got;
}
DEFINE_PRIM(_I32,__net_receive,_ABSTRACT(realtime_net_socket) _ABSTRACT(realtime_bytes) _I32 _I32);

/* All `length` bytes of `buffer` from `offset`, or false. */
HL_PRIM bool HL_NAME(__net_send)( realtime_net_socket *socket, realtime_bytes *buffer, int offset, int length ) {
	realtime_net_fd fd = realtime_net_live(socket);
	if( offset < 0 || length < 0 || offset > buffer->length - length ) hl_error("std.net: send outside the buffer");
	bool sent = true;
	hl_blocking(true);
	if( length == 0 ) {
		int count;
		do {
			count = (int)send(fd,(const char *)buffer->data + offset,0,REALTIME_NET_SEND_FLAGS);
		} while( count < 0
#if !defined(_WIN32)
			&& errno == EINTR
#endif
		);
		if( count < 0 ) sent = realtime_net_fail();
	} else {
		while( length > 0 ) {
			int count;
			do {
				count = (int)send(fd,(const char *)buffer->data + offset,length,REALTIME_NET_SEND_FLAGS);
			} while( count < 0
#if !defined(_WIN32)
				&& errno == EINTR
#endif
			);
			if( count < 0 ) { sent = realtime_net_fail(); break; }
			if( count == 0 ) { sent = realtime_net_fail_kind(REALTIME_IO_CLOSED,0); break; }
			offset += count;
			length -= count;
		}
	}
	hl_blocking(false);
	return sent;
}
DEFINE_PRIM(_BOOL,__net_send,_ABSTRACT(realtime_net_socket) _ABSTRACT(realtime_bytes) _I32 _I32);

/* One datagram of `length` bytes to `address`, or false. */
HL_PRIM bool HL_NAME(__net_send_to)( realtime_net_socket *socket, realtime_bytes *buffer, int offset, int length,
		realtime_bytes *address ) {
	realtime_net_fd fd = realtime_net_live(socket);
	if( offset < 0 || length < 0 || offset > buffer->length - length ) hl_error("std.net: send outside the buffer");
	struct sockaddr_storage target;
	socklen_t size = realtime_net_sockaddr(address,&target);
	if( size == 0 ) return realtime_net_fail_kind(REALTIME_NET_UNSUPPORTED,0);
	int count;
	hl_blocking(true);
	do {
		count = (int)sendto(fd,(const char *)buffer->data + offset,length,REALTIME_NET_SEND_FLAGS,
			(struct sockaddr *)&target,size);
	} while( count < 0
#if !defined(_WIN32)
		&& errno == EINTR
#endif
	);
	hl_blocking(false);
	return count >= 0 || realtime_net_fail();
}
DEFINE_PRIM(_BOOL,__net_send_to,_ABSTRACT(realtime_net_socket) _ABSTRACT(realtime_bytes) _I32 _I32 _ABSTRACT(realtime_bytes));

/* One datagram into `buffer` at `offset` (cut to `length`), its sender into `from`: its length, or -1. */
HL_PRIM int HL_NAME(__net_receive_from)( realtime_net_socket *socket, realtime_bytes *buffer, int offset, int length,
		realtime_bytes *from ) {
	realtime_net_fd fd = realtime_net_live(socket);
	if( offset < 0 || length < 0 || offset > buffer->length - length ) hl_error("std.net: receive outside the buffer");
	if( from == NULL || from->length < REALTIME_NET_ADDRESS ) hl_error("std.net: a malformed address");
	struct sockaddr_storage sender;
	socklen_t size;
	int got;
	hl_blocking(true);
	do {
		size = sizeof(sender);
		got = (int)recvfrom(fd,(char *)buffer->data + offset,length,0,(struct sockaddr *)&sender,&size);
	} while( got < 0
#if !defined(_WIN32)
		&& errno == EINTR
#endif
	);
	hl_blocking(false);
	if( got < 0 ) { realtime_net_fail(); return -1; }
	realtime_net_write_address((struct sockaddr *)&sender,from->data);
	return got;
}
DEFINE_PRIM(_I32,__net_receive_from,_ABSTRACT(realtime_net_socket) _ABSTRACT(realtime_bytes) _I32 _I32 _ABSTRACT(realtime_bytes));

/* A UDP socket's fixed peer, or false. */
HL_PRIM bool HL_NAME(__net_connect_datagrams)( realtime_net_socket *socket, realtime_bytes *address ) {
	realtime_net_fd fd = realtime_net_live(socket);
	struct sockaddr_storage target;
	socklen_t size = realtime_net_sockaddr(address,&target);
	if( size == 0 ) return realtime_net_fail_kind(REALTIME_NET_UNSUPPORTED,0);
	return connect(fd,(struct sockaddr *)&target,size) == 0 || realtime_net_fail();
}
DEFINE_PRIM(_BOOL,__net_connect_datagrams,_ABSTRACT(realtime_net_socket) _ABSTRACT(realtime_bytes));

/* How long a receive (`receive`) or a send waits before it fails as timed out: `milliseconds`, 0 for as long as it takes. */
HL_PRIM bool HL_NAME(__net_set_timeout)( realtime_net_socket *socket, bool receive, int milliseconds ) {
	realtime_net_fd fd = realtime_net_live(socket);
	int option = receive ? SO_RCVTIMEO : SO_SNDTIMEO;
#ifdef HL_WIN
	DWORD value = (DWORD)milliseconds;
	return setsockopt(fd,SOL_SOCKET,option,(const char *)&value,sizeof(value)) == 0 || realtime_net_fail();
#else
	struct timeval value;
	value.tv_sec = milliseconds / 1000;
	value.tv_usec = (milliseconds % 1000) * 1000;
	return setsockopt(fd,SOL_SOCKET,option,&value,sizeof(value)) == 0 || realtime_net_fail();
#endif
}
DEFINE_PRIM(_BOOL,__net_set_timeout,_ABSTRACT(realtime_net_socket) _BOOL _I32);

/* Ends a direction of a connection: 0 reading, 1 writing, 2 both. */
HL_PRIM bool HL_NAME(__net_shutdown)( realtime_net_socket *socket, int how ) {
	realtime_net_fd fd = realtime_net_live(socket);
#ifdef HL_WIN
	int native = how == 0 ? SD_RECEIVE : how == 1 ? SD_SEND : SD_BOTH;
#else
	int native = how == 0 ? SHUT_RD : how == 1 ? SHUT_WR : SHUT_RDWR;
#endif
	return shutdown(fd,native) == 0 || realtime_net_fail();
}
DEFINE_PRIM(_BOOL,__net_shutdown,_ABSTRACT(realtime_net_socket) _I32);

/* The socket's own address (`peer` false) or its peer's, into `out`, or false. */
HL_PRIM bool HL_NAME(__net_address)( realtime_net_socket *socket, bool peer, realtime_bytes *out ) {
	realtime_net_fd fd = realtime_net_live(socket);
	if( out == NULL || out->length < REALTIME_NET_ADDRESS ) hl_error("std.net: a malformed address");
	struct sockaddr_storage address;
	socklen_t size = sizeof(address);
	int status = peer ? getpeername(fd,(struct sockaddr *)&address,&size) : getsockname(fd,(struct sockaddr *)&address,&size);
	if( status != 0 ) return realtime_net_fail();
	return realtime_net_write_address((struct sockaddr *)&address,out->data) || realtime_net_fail_kind(REALTIME_NET_UNSUPPORTED,0);
}
DEFINE_PRIM(_BOOL,__net_address,_ABSTRACT(realtime_net_socket) _BOOL _ABSTRACT(realtime_bytes));

/* Closes the socket; closing it again does nothing. */
HL_PRIM bool HL_NAME(__net_close)( realtime_net_socket *socket ) {
	if( socket == NULL || !socket->open ) return true;
	socket->open = false;
	return realtime_net_close_fd(socket->fd) == 0 || realtime_net_fail();
}
DEFINE_PRIM(_BOOL,__net_close,_ABSTRACT(realtime_net_socket));
