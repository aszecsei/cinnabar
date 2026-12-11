package cook

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import win "core:sys/windows"

// move_file moves a file or a directory. Unlike os.rename, it never replaces what is at the destination, and it moves
// a file to another volume, as between roots on two drives. A directory moves only on its volume.
move_file :: proc(from, to: string) -> (error: string) {
	flags: win.DWORD = os.is_dir(from) ? 0 : win.MOVEFILE_COPY_ALLOWED | win.MOVEFILE_WRITE_THROUGH
	if !win.MoveFileExW(
		win.utf8_to_wstring(from, context.temp_allocator),
		win.utf8_to_wstring(to, context.temp_allocator),
		flags,
	) {
		return os.error_string(os.Platform_Error(win.GetLastError()))
	}
	return ""
}

// read_root_file reads a file in a content root, which another cook may be renaming into place with write_blob while
// it reads, as two cooks of one root do with a new .meta file, and an operation of the daemon's does with a script
// whose requires it rewrites. Windows refuses to open a file that is being renamed, until the rename lets go of it,
// unless the open lets others delete it, which core:os's open does not. This open does, so it finds the file there,
// or not there.
read_root_file :: proc(
	path: string,
	allocator: runtime.Allocator,
) -> (
	data: []byte,
	err: os.Error,
) {
	// Like core:os, it gives Windows a path of 248 bytes or more as \\?\ and backslashes, which a path of MAX_PATH
	// or more needs.
	name := path
	if len(path) >= 248 && filepath.is_abs(path) && !strings.has_prefix(path, "//") {
		name, _ = strings.replace_all(
			fmt.tprintf(`\\?\%s`, path),
			"/",
			`\`,
			context.temp_allocator,
		)
	}
	handle := win.CreateFileW(
		win.utf8_to_wstring(name, context.temp_allocator),
		win.GENERIC_READ,
		win.FILE_SHARE_READ | win.FILE_SHARE_WRITE | win.FILE_SHARE_DELETE,
		nil,
		win.OPEN_EXISTING,
		win.FILE_ATTRIBUTE_NORMAL,
		nil,
	)
	if handle == win.INVALID_HANDLE_VALUE {
		// As core:os gives them.
		switch e := win.GetLastError(); e {
		case win.ERROR_FILE_NOT_FOUND, win.ERROR_PATH_NOT_FOUND:
			return nil, .Not_Exist
		case win.ERROR_ACCESS_DENIED, win.ERROR_SHARING_VIOLATION:
			return nil, .Permission_Denied
		case:
			return nil, os.Platform_Error(e)
		}
	}
	f := os.new_file(uintptr(handle), path)
	defer os.close(f)
	return os.read_entire_file_from_file(f, allocator)
}

// recycle sends files and directories to the Recycle Bin, without asking.
recycle :: proc(paths: []string) -> bool {
	if len(paths) == 0 {
		return true
	}
	// pFrom is a list of absolute paths with backslashes, each ending with a zero, and another zero after the last.
	list := make([dynamic]u16, context.temp_allocator)
	for path in paths {
		wide := win.utf8_to_utf16(
			strings.join(
				strings.split(path, "/", context.temp_allocator),
				"\\",
				context.temp_allocator,
			),
			context.temp_allocator,
		)
		append(&list, ..wide)
		append(&list, 0)
	}
	append(&list, 0)
	op := win.SHFILEOPSTRUCTW {
		wFunc  = win.FO_DELETE,
		pFrom  = win.PCZZWSTR(raw_data(list)),
		fFlags = win.FOF_ALLOWUNDO | win.FOF_NO_UI,
	}
	return win.SHFileOperationW(&op) == 0 && !op.fAnyOperationsAborted
}
