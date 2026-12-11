package cook

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"

// A cook reads a .meta file that another cook of its root may be writing with write_blob at the same moment. For a
// moment after write_blob renames the file into place, Windows refuses readers that do not let others delete it.
// Threads that read each file as it appears find it there, or not there, and never refused.
@(test)
a_file_that_write_blob_renames_into_place_can_be_read_at_once :: proc(t: ^testing.T) {
	tree := make_tree(t, {})
	defer remove_tree(tree)
	Reads :: struct {
		dir:     string,
		// The file that the test writes now, which the threads read.
		current: int,
		done:    bool,
		read:    int,
		failed:  int,
	}
	reads := Reads {
		dir = tree.dir,
	}
	threads: [4]^thread.Thread
	for &th in threads {
		th = thread.create_and_start_with_poly_data(&reads, proc(reads: ^Reads) {
			for !sync.atomic_load(&reads.done) {
				path := fmt.tprintf("%s/f%d.meta", reads.dir, sync.atomic_load(&reads.current))
				_, err := read_root_file(path, context.temp_allocator)
				if err == nil {
					sync.atomic_add(&reads.read, 1)
				} else if err != .Not_Exist {
					sync.atomic_add(&reads.failed, 1)
				}
				free_all(context.temp_allocator)
			}
		})
	}
	text := "guid = 00112233445566778899aabbccddeeff\n"
	for i in 0 ..< 200 {
		sync.atomic_store(&reads.current, i)
		testing.expect(
			t,
			write_blob(fmt.tprintf("%s/f%d.meta", tree.dir, i), transmute([]byte)text),
		)
	}
	sync.atomic_store(&reads.done, true)
	for th in threads {
		thread.join(th)
		thread.destroy(th)
	}
	testing.expect(t, reads.read > 0)
	testing.expect_value(t, reads.failed, 0)
}

// A root can be deep enough that a file's path is MAX_PATH or longer, which Windows opens only by its \\?\ form. The
// test writes the file by that form, as core:os gives Windows a path as it is where the registry allows long paths.
@(test)
a_root_file_whose_path_is_longer_than_max_path_can_be_read :: proc(t: ^testing.T) {
	tree := make_tree(t, {})
	defer remove_tree(tree)
	path := fmt.tprintf(
		"%s/%s.luau.meta",
		tree.dir,
		strings.repeat("a", 240, context.temp_allocator),
	)
	testing.expect(t, len(path) >= 260)
	long, _ := strings.replace_all(fmt.tprintf(`\\?\%s`, path), "/", `\`, context.temp_allocator)
	text := "guid = 00112233445566778899aabbccddeeff\n"
	testing.expect_value(t, os.write_entire_file(long, transmute([]byte)text), nil)
	defer os.remove(long)
	data, err := read_root_file(path, context.temp_allocator)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, string(data), text)
}
