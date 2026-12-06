package core

import "core:path/filepath"
import "core:testing"

@(test)
game_paths_default_to_the_executables_directory :: proc(t: ^testing.T) {
	exe_dir, _ := filepath.join({filepath.dir(#file), "exe"}, context.temp_allocator)
	content, project, user := game_paths(exe_dir, "", "", "", context.temp_allocator)
	expected_content, _ := filepath.join({exe_dir, "content"}, context.temp_allocator)
	expected_project, _ := filepath.join({exe_dir, "project.settings"}, context.temp_allocator)
	expected_user, _ := filepath.join({exe_dir, "project.user.settings"}, context.temp_allocator)
	testing.expect_value(t, content, expected_content)
	testing.expect_value(t, project, expected_project)
	testing.expect_value(t, user, expected_user)
}

@(test)
game_paths_keep_the_given_paths_and_make_them_absolute :: proc(t: ^testing.T) {
	content, project, user := game_paths(
		"ignored",
		"cache/dev",
		"samples/game/project.settings",
		"",
		context.temp_allocator,
	)
	testing.expect(t, filepath.is_abs(content), "the content directory is absolute")
	testing.expect(t, filepath.is_abs(project), "the project path is absolute")
	testing.expect_value(t, filepath.dir(user), filepath.dir(project))
	testing.expect(
		t,
		filepath.base(user) == "project.user.settings",
		"without a user file named, it is the one beside the project's",
	)
	testing.expect(
		t,
		filepath.base(project) == "project.settings",
		"the project path keeps its file",
	)
	testing.expect(t, filepath.base(content) == "dev", "the content directory keeps its name")
}

@(test)
the_dev_save_folder_is_the_projects_build_save :: proc(t: ^testing.T) {
	dir := dev_save_dir("samples/game/project.settings", context.temp_allocator)
	expected, _ := filepath.join({"samples/game", "build", "save"}, context.temp_allocator)
	testing.expect_value(t, dir, expected)
}

// A release names its user file, in its save folder, and a file beside the project's is then not the user's.
@(test)
game_paths_keep_a_named_user_file :: proc(t: ^testing.T) {
	_, project, user := game_paths(
		"exe",
		"",
		"",
		"data/game/project.user.settings",
		context.temp_allocator,
	)
	testing.expect(t, filepath.is_abs(user), "the user file's path is absolute")
	testing.expect(t, filepath.dir(user) != filepath.dir(project))
	testing.expect_value(t, filepath.base(filepath.dir(user)), "game")
}

@(test)
the_user_file_beside_a_project_file_has_user_before_its_extension :: proc(t: ^testing.T) {
	testing.expect_value(
		t,
		user_settings_beside("samples/game/project.settings", context.temp_allocator),
		"samples/game/project.user.settings",
	)
	testing.expect_value(
		t,
		user_settings_beside("a.b/settings", context.temp_allocator),
		"a.b/settings.user",
	)
}
