package audio_host

import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

import audio "cinnabar:core/audio"

// The user's file names the backend if it names one; the project's otherwise; neither gives "". The user's file is the
// one that the host names, which a release keeps in its save folder: a file beside the project's is not read.
@(test)
the_user_file_names_the_backend_first :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "audio_host_test_*", context.temp_allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(dir)
	project := fmt.tprintf("%s/project.settings", dir)
	beside := fmt.tprintf("%s/project.user.settings", dir)
	testing.expect(t, os.make_directory(fmt.tprintf("%s/save", dir)) == nil)
	user := fmt.tprintf("%s/save/project.user.settings", dir)
	testing.expect_value(t, backend_setting(project, user, context.temp_allocator), "")
	testing.expect(
		t,
		os.write_entire_file(project, "# Audio.\naudio.backend = mixer\noutput = Sdr\n") == nil,
	)
	testing.expect_value(t, backend_setting(project, user, context.temp_allocator), "mixer")
	testing.expect(t, os.write_entire_file(beside, "audio.backend = beside\n") == nil)
	testing.expect_value(t, backend_setting(project, user, context.temp_allocator), "mixer")
	testing.expect(t, os.write_entire_file(user, "audio.backend = none\n") == nil)
	testing.expect_value(t, backend_setting(project, user, context.temp_allocator), "none")
}

// A read takes any range, and reads what is there.
@(test)
file_reads_a_range :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "audio_host_test_*", context.temp_allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/range.blob", dir)
	testing.expect(t, os.write_entire_file(path, "0123456789") == nil)

	file := file_open(strings.clone_to_cstring(path, context.temp_allocator))
	testing.expect(t, file != nil)
	defer file_close(file)
	buffer: [4]u8
	testing.expect_value(t, file_read_at(file, 3, &buffer[0], 4), 4)
	testing.expect_value(t, string(buffer[:]), "3456")
	testing.expect_value(t, file_read_at(file, 8, &buffer[0], 4), 2)
	testing.expect_value(t, string(buffer[:2]), "89")
	testing.expect_value(t, file_read_at(file, 100, &buffer[0], 4), 0)
	testing.expect(t, file_open("no such file") == nil)
}

// The cooker writes a blob by renaming a new file over it (write_blob in tools/cook/assets.odin). Windows refuses that
// while the blob is open, even with FILE_SHARE_DELETE, which is why a stream closes its file after each read. If this
// ever starts to succeed, a stream could hold its file open and keep playing the old contents.
@(test)
a_file_that_is_open_cannot_be_replaced :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "audio_host_test_*", context.temp_allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/sound.blob", dir)
	temporary := fmt.tprintf("%s.tmp", path)
	testing.expect(t, os.write_entire_file(path, "old contents") == nil)
	testing.expect(t, os.write_entire_file(temporary, "new contents") == nil)

	file := file_open(strings.clone_to_cstring(path, context.temp_allocator))
	testing.expect(t, file != nil)
	testing.expect(t, os.rename(temporary, path) != nil)
	file_close(file)
	testing.expect_value(t, os.rename(temporary, path), nil)
}

// A reader that closes its file between reads sees a replacement in the modification time.
@(test)
file_modified_changes_with_a_replacement :: proc(t: ^testing.T) {
	dir, err := os.make_directory_temp("", "audio_host_test_*", context.temp_allocator)
	testing.expect(t, err == nil)
	defer os.remove_all(dir)
	path := fmt.tprintf("%s/sound.blob", dir)
	name := strings.clone_to_cstring(path, context.temp_allocator)
	temporary := fmt.tprintf("%s.tmp", path)
	testing.expect(t, os.write_entire_file(path, "old contents") == nil)

	file := file_open(name)
	before := file_modified(file)
	testing.expect(t, before != 0)
	file_close(file)

	testing.expect(t, os.write_entire_file(temporary, "new contents") == nil)
	testing.expect_value(t, os.rename(temporary, path), nil)
	// The replacement's time is set a minute on, so the test does not wait for the file system's clock to move.
	later := time.time_add(time.now(), time.Minute)
	testing.expect(t, os.change_times(path, later, later) == nil)

	file = file_open(name)
	defer file_close(file)
	testing.expect(t, file_modified(file) != before)
}

// A backend's line reaches the host's logger at its level, as the backend wrote it, with no temporary allocator: a
// backend logs from its own threads and from jobs (see host_context). A line with a level out of range is dropped.
@(test)
a_backend_line_reaches_the_logger :: proc(t: ^testing.T) {
	Heard :: struct {
		levels: [8]log.Level,
		texts:  [8]string,
		count:  int,
		temp:   bool,
	}
	hear :: proc(
		data: rawptr,
		level: log.Level,
		text: string,
		options: log.Options,
		location := #caller_location,
	) {
		h := (^Heard)(data)
		h.levels[h.count], h.texts[h.count] = level, text
		h.count += 1
		if context.temp_allocator.procedure != nil {
			h.temp = true
		}
	}
	heard: Heard
	host: audio.Host
	{
		context.logger = {
			procedure    = hear,
			data         = &heard,
			lowest_level = .Debug,
		}
		host = table(nil, nil)
	}
	for level in audio.Log_Level {
		host.log(level, "a line")
	}
	host.log(audio.Log_Level(7), "a level out of range")
	testing.expect_value(t, heard.count, 4)
	testing.expect_value(
		t,
		heard.levels,
		[8]log.Level{0 = .Debug, 1 = .Info, 2 = .Warning, 3 = .Error},
	)
	testing.expect_value(t, heard.texts[3], "a line")
	testing.expect(t, !heard.temp)
}
