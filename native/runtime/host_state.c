#include "runtime.h"

/* The host primitives std reaches beyond files and streams: exclusive file locks and private directories (std.fs.FileLock,
   std.fs.Files.createPrivateDirectory), which fail as the rest of std.fs fails, by recording why (`__fs_error`); the process's
   session and other processes' liveness (std.process.Environment); and secure random bytes (std.random.SecureRandom). */
#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif
#include "fs_system.h"
#ifdef HL_WIN
#include <windows.h>
#include <aclapi.h>
#include <bcrypt.h>
#include <wchar.h>
#else
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>
#endif

typedef struct realtime_file_lock {
	void (*finalize)(void *);
#ifdef HL_WIN
	HANDLE file;
	OVERLAPPED overlapped;
#else
	int file;
#endif
	bool closed;
} realtime_file_lock;

#ifdef HL_WIN
static bool realtime_host_current_sid(PSID *sid, void **storage) {
	HANDLE token = NULL;
	if (!OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &token)) return false;
	DWORD needed = 0;
	GetTokenInformation(token, TokenUser, NULL, 0, &needed);
	if (needed == 0) { CloseHandle(token); return false; }
	*storage = malloc(needed);
	if (*storage == NULL) { CloseHandle(token); SetLastError(ERROR_NOT_ENOUGH_MEMORY); return false; }
	bool result = GetTokenInformation(token, TokenUser, *storage, needed, &needed) != 0;
	CloseHandle(token);
	if (result) *sid = ((TOKEN_USER *)*storage)->User.Sid;
	return result;
}

static bool realtime_host_security_attributes(SECURITY_ATTRIBUTES *attributes,
	SECURITY_DESCRIPTOR *descriptor, ACL **acl, void **sid_storage) {
	PSID sid = NULL;
	if (!realtime_host_current_sid(&sid, sid_storage)) return false;
	DWORD size = sizeof(ACL) + GetLengthSid(sid) + sizeof(ACCESS_ALLOWED_ACE);
	*acl = malloc(size);
	if (*acl == NULL) { free(*sid_storage); *sid_storage = NULL; SetLastError(ERROR_NOT_ENOUGH_MEMORY); return false; }
	if (!InitializeAcl(*acl, size, ACL_REVISION) ||
		!AddAccessAllowedAceEx(*acl, ACL_REVISION,
			OBJECT_INHERIT_ACE | CONTAINER_INHERIT_ACE, GENERIC_ALL, sid) ||
		!InitializeSecurityDescriptor(descriptor, SECURITY_DESCRIPTOR_REVISION) ||
		/* Owned by the user: an elevated administrator's new files are otherwise owned by the Administrators group. */
		!SetSecurityDescriptorOwner(descriptor, sid, FALSE) ||
		!SetSecurityDescriptorDacl(descriptor, TRUE, *acl, FALSE) ||
		!SetSecurityDescriptorControl(descriptor, SE_DACL_PROTECTED, SE_DACL_PROTECTED)) {
		free(*acl); free(*sid_storage); *acl = NULL; *sid_storage = NULL; return false;
	}
	attributes->nLength = sizeof(*attributes);
	attributes->lpSecurityDescriptor = descriptor;
	attributes->bInheritHandle = FALSE;
	return true;
}

static bool realtime_host_private_handle(HANDLE file, bool directory) {
	BY_HANDLE_FILE_INFORMATION info;
	if (!GetFileInformationByHandle(file, &info) ||
		(info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0 ||
		((info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) != directory ||
		(!directory && info.nNumberOfLinks != 1)) return false;
	PSID owner = NULL, user = NULL;
	PACL dacl = NULL;
	PSECURITY_DESCRIPTOR security = NULL;
	void *user_storage = NULL;
	DWORD status = GetSecurityInfo(file, SE_FILE_OBJECT, OWNER_SECURITY_INFORMATION |
		DACL_SECURITY_INFORMATION, &owner, NULL, &dacl, NULL, &security);
	bool valid = status == ERROR_SUCCESS && owner != NULL && dacl != NULL &&
		realtime_host_current_sid(&user, &user_storage) && EqualSid(owner, user);
	if (valid) {
		for (DWORD index = 0; index < dacl->AceCount; index++) {
			void *raw = NULL;
			if (!GetAce(dacl, index, &raw)) { valid = false; break; }
			ACE_HEADER *header = raw;
			if (header->AceType != ACCESS_ALLOWED_ACE_TYPE) { valid = false; break; }
			ACCESS_ALLOWED_ACE *ace = raw;
			if (!EqualSid(&ace->SidStart, user)) { valid = false; break; }
		}
	}
	free(user_storage);
	if (security != NULL) LocalFree(security);
	return valid;
}

static HANDLE realtime_host_open_path(vstring *path, bool directory, DWORD access) {
	DWORD flags = FILE_FLAG_OPEN_REPARSE_POINT | (directory ? FILE_FLAG_BACKUP_SEMANTICS : 0);
	return CreateFileW((const wchar_t *)realtime_string_ustr(path), access,
		FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL, OPEN_EXISTING, flags, NULL);
}

/* Gives an existing file or directory the user-only security a new one gets, as chmod 700 does: one created before, or
   by a tool that left it inheriting its parent's entries (SYSTEM and Administrators in %LOCALAPPDATA%). A link, or a file
   with several names, stays refused. The handle needs READ_CONTROL, WRITE_DAC and WRITE_OWNER. */
static bool realtime_host_make_private(HANDLE file, bool directory) {
	if (realtime_host_private_handle(file, directory)) return true;
	BY_HANDLE_FILE_INFORMATION info;
	if (!GetFileInformationByHandle(file, &info) ||
		(info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0 ||
		((info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) != directory ||
		(!directory && info.nNumberOfLinks != 1)) return false;
	SECURITY_ATTRIBUTES attributes = {0};
	SECURITY_DESCRIPTOR descriptor;
	ACL *acl = NULL;
	void *sid_storage = NULL;
	if (!realtime_host_security_attributes(&attributes, &descriptor, &acl, &sid_storage)) return false;
	PSID owner = NULL;
	BOOL defaulted = FALSE;
	DWORD status = GetSecurityDescriptorOwner(&descriptor, &owner, &defaulted) ? SetSecurityInfo(file, SE_FILE_OBJECT,
		OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION, owner, NULL, acl,
		NULL) : GetLastError();
	free(acl); free(sid_storage);
	return status == ERROR_SUCCESS && realtime_host_private_handle(file, directory);
}
#else
static char *realtime_host_path(vstring *path) { return realtime_utf8_copy(path); }

static bool realtime_host_private_path(vstring *path, bool directory) {
	char *owned = realtime_host_path(path);
	struct stat info;
	bool result = lstat(owned, &info) == 0 && (directory ? S_ISDIR(info.st_mode) : S_ISREG(info.st_mode)) &&
		info.st_uid == geteuid() && (info.st_mode & 077) == 0 && (directory || info.st_nlink == 1);
	free(owned);
	return result;
}
#endif

/* Creates the directory `path` only this user can reach, or makes an existing one of this user's so (chmod 700); a link is
   never followed. False after recording why: PermissionDenied when what is there belongs to someone else or cannot be made
   private. */
HL_PRIM bool HL_NAME(__fs_create_private_directory)(vstring *path) {
#ifdef HL_WIN
	SECURITY_ATTRIBUTES attributes = {0};
	SECURITY_DESCRIPTOR descriptor;
	ACL *acl = NULL;
	void *sid_storage = NULL;
	if (!realtime_host_security_attributes(&attributes, &descriptor, &acl, &sid_storage)) return realtime_fs_fail(GetLastError());
	const wchar_t *value = (const wchar_t *)realtime_string_ustr(path);
	bool created = CreateDirectoryW(value, &attributes) != 0;
	DWORD error = created ? ERROR_SUCCESS : GetLastError();
	free(acl); free(sid_storage);
	if (!created && error != ERROR_ALREADY_EXISTS) return realtime_fs_fail(error);
	HANDLE directory = realtime_host_open_path(path, true, FILE_READ_ATTRIBUTES | READ_CONTROL | WRITE_DAC | WRITE_OWNER);
	if (directory == INVALID_HANDLE_VALUE) return realtime_fs_fail(GetLastError());
	bool result = realtime_host_make_private(directory, true);
	CloseHandle(directory);
	return result ? realtime_fs_succeed() : realtime_fs_fail(ERROR_ACCESS_DENIED);
#else
	char *owned = realtime_host_path(path);
	bool created = mkdir(owned, 0700) == 0;
	int error = errno;
	struct stat info;
	if (!created && error == EEXIST && lstat(owned, &info) == 0 && S_ISDIR(info.st_mode) && info.st_uid == geteuid() &&
		(info.st_mode & 077) != 0)
		chmod(owned, info.st_mode & 0700);
	free(owned);
	if (!created && error != EEXIST) return realtime_fs_fail(error);
	return realtime_host_private_path(path, true) ? realtime_fs_succeed() : realtime_fs_fail(EACCES);
#endif
}
DEFINE_PRIM(_BOOL,__fs_create_private_directory,_STRING);

static void realtime_file_lock_close(void *value) {
	realtime_file_lock *lock = value;
	if (lock->closed) return;
#ifdef HL_WIN
	if (lock->file != INVALID_HANDLE_VALUE) {
		UnlockFileEx(lock->file, 0, MAXDWORD, MAXDWORD, &lock->overlapped);
		CloseHandle(lock->file);
		lock->file = INVALID_HANDLE_VALUE;
	}
#else
	if (lock->file >= 0) { flock(lock->file, LOCK_UN); close(lock->file); lock->file = -1; }
#endif
	lock->closed = true;
}

/* Takes the exclusive lock of the file `path`, created private to this user when missing, without waiting. Null either when
   another process holds it, recording success, or after recording why it could not be taken: PermissionDenied when the
   file is not a private regular file of this user's. The lock ends with `__fs_lock_release`, the process, or collection. */
HL_PRIM realtime_file_lock *HL_NAME(__fs_lock_try)(vstring *path) {
#ifdef HL_WIN
	SECURITY_ATTRIBUTES attributes = {0};
	SECURITY_DESCRIPTOR descriptor;
	ACL *acl = NULL;
	void *sid_storage = NULL;
	if (!realtime_host_security_attributes(&attributes, &descriptor, &acl, &sid_storage)) {
		realtime_fs_fail(GetLastError());
		return NULL;
	}
	/* Another program, such as a virus scanner, may have the file open for a moment: that is retried for a second. */
	HANDLE file = INVALID_HANDLE_VALUE;
	DWORD opened = ERROR_SUCCESS;
	for (int attempt = 0; attempt < 100; attempt++) {
		file = CreateFileW((const wchar_t *)realtime_string_ustr(path),
			GENERIC_READ | GENERIC_WRITE | READ_CONTROL | WRITE_DAC | WRITE_OWNER, FILE_SHARE_READ | FILE_SHARE_WRITE,
			&attributes, OPEN_ALWAYS, FILE_FLAG_OPEN_REPARSE_POINT, NULL);
		opened = GetLastError();
		if (file != INVALID_HANDLE_VALUE || opened != ERROR_SHARING_VIOLATION) break;
		hl_blocking(true);
		Sleep(10);
		hl_blocking(false);
	}
	free(acl); free(sid_storage);
	if (file == INVALID_HANDLE_VALUE) { realtime_fs_fail(opened); return NULL; }
	if (!realtime_host_make_private(file, false)) { CloseHandle(file); realtime_fs_fail(ERROR_ACCESS_DENIED); return NULL; }
	OVERLAPPED overlapped = {0};
	if (!LockFileEx(file, LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY, 0, MAXDWORD, MAXDWORD, &overlapped)) {
		DWORD error = GetLastError();
		CloseHandle(file);
		if (error == ERROR_LOCK_VIOLATION) realtime_fs_succeed(); else realtime_fs_fail(error);
		return NULL;
	}
	realtime_file_lock *lock = hl_gc_alloc_finalizer(sizeof(realtime_file_lock));
	memset(lock, 0, sizeof(*lock));
	lock->finalize = realtime_file_lock_close; lock->file = file; lock->overlapped = overlapped;
	realtime_fs_succeed();
	return lock;
#else
	char *owned = realtime_host_path(path);
	/* O_CLOEXEC: a child that outlives this process must not keep its lock. */
	int file = open(owned, O_RDWR | O_CREAT | O_CLOEXEC
#ifdef O_NOFOLLOW
		| O_NOFOLLOW
#endif
	, 0600);
	int opened = errno;
	free(owned);
	if (file < 0) { realtime_fs_fail(opened); return NULL; }
	struct stat info;
	if (fstat(file, &info) != 0 || !S_ISREG(info.st_mode) || info.st_uid != geteuid() ||
		(info.st_mode & 077) != 0 || info.st_nlink != 1) { close(file); realtime_fs_fail(EACCES); return NULL; }
	if (flock(file, LOCK_EX | LOCK_NB) != 0) {
		int error = errno; close(file);
		if (error == EWOULDBLOCK || error == EAGAIN) realtime_fs_succeed(); else realtime_fs_fail(error);
		return NULL;
	}
	realtime_file_lock *lock = hl_gc_alloc_finalizer(sizeof(realtime_file_lock));
	memset(lock, 0, sizeof(*lock));
	lock->finalize = realtime_file_lock_close; lock->file = file;
	realtime_fs_succeed();
	return lock;
#endif
}
DEFINE_PRIM(_ABSTRACT(realtime_file_lock),__fs_lock_try,_STRING);

HL_PRIM void HL_NAME(__fs_lock_release)(realtime_file_lock *lock) {
	if (lock != NULL) realtime_file_lock_close(lock);
}
DEFINE_PRIM(_VOID,__fs_lock_release,_ABSTRACT(realtime_file_lock));

/* Leaves the caller's session and process group on POSIX, so stopping the program that started this process (a build a
   tool runs in its own group, which it kills when the build ends) does not stop it too. A group's leader cannot start a
   session, and needs none: no other group holds it. Windows starts a detached child in a group of its own. */
HL_PRIM void HL_NAME(__process_leave_session)(void) {
#ifndef HL_WIN
	(void)setsid();
#endif
}
DEFINE_PRIM(_VOID,__process_leave_session,_NO_ARG);

/* True while a process with this id is running, or exists and this one may not look at it. */
HL_PRIM bool HL_NAME(__process_running)(int pid) {
#ifdef HL_WIN
	if (pid <= 0) return false;
	HANDLE process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE, FALSE, (DWORD)pid);
	if (process == NULL) return GetLastError() == ERROR_ACCESS_DENIED;
	DWORD status = 0;
	bool alive = GetExitCodeProcess(process, &status) && status == STILL_ACTIVE;
	if (alive && WaitForSingleObject(process, 0) == WAIT_OBJECT_0) alive = false;
	CloseHandle(process);
	return alive;
#else
	if (pid <= 0) return false;
	return kill((pid_t)pid, 0) == 0 || errno == EPERM;
#endif
}
DEFINE_PRIM(_BOOL,__process_running,_I32);

/* Fills `out` from the operating system's secure source; an error when it cannot. */
HL_PRIM void HL_NAME(__random_secure_bytes)(realtime_bytes *out) {
	int length = out->length;
	if (length <= 0) return;
#ifdef HL_WIN
	if (BCryptGenRandom(NULL, out->data, (ULONG)length, BCRYPT_USE_SYSTEM_PREFERRED_RNG) != 0)
		hl_error("Could not read secure random bytes");
#else
	int fd = open("/dev/urandom", O_RDONLY
#ifdef O_CLOEXEC
		| O_CLOEXEC
#endif
	);
	if (fd < 0) hl_error("Could not open the secure random source");
	int offset = 0;
	while (offset < length) {
		ssize_t count = read(fd, out->data + offset, (size_t)(length - offset));
		if (count < 0 && errno == EINTR) continue;
		if (count <= 0) { close(fd); hl_error("Could not read the secure random source"); }
		offset += (int)count;
	}
	close(fd);
#endif
}
DEFINE_PRIM(_VOID,__random_secure_bytes,_ABSTRACT(realtime_bytes));
