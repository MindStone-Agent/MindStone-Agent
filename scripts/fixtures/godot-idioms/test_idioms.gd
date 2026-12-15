extends GutTest
## The GUT idioms an agent is likely to use, run on Godot 4.8 under GUT 9.7.1 (which declares 4.7.999 as its top
## version). Not part of the fixture: scripts/smoke-sandbox-godot.sh copies it in for one run.

class Thing:
	extends Node
	signal done(value)
	var count := 0

	func bump() -> int:
		count += 1
		return count

	func finish() -> void:
		done.emit(count)


var params = ParameterFactory.named_parameters(["a", "b", "sum"], [[1, 2, 3], [2, 2, 4]])


func test_signal_with_parameters() -> void:
	var t := Thing.new()
	add_child_autofree(t)
	watch_signals(t)
	t.bump()
	t.finish()
	assert_signal_emitted_with_parameters(t, "done", [1])


func test_autofree() -> void:
	var n = autofree(Node.new())
	assert_not_null(n)


func test_double_with_a_stubbed_return() -> void:
	var d = double(Thing).new()
	stub(d, "bump").to_return(42)
	assert_eq(d.bump(), 42)
	assert_called(d, "bump")


func test_double_of_a_project_class() -> void:
	var d = double(Collectible).new()
	d.collect()
	assert_called(d, "collect")


func test_await_frames() -> void:
	var t := Thing.new()
	add_child_autofree(t)
	await wait_process_frames(2)
	assert_true(is_instance_valid(t))


func test_wait_for_signal() -> void:
	var t := Thing.new()
	add_child_autofree(t)
	get_tree().create_timer(0.05).timeout.connect(t.finish)
	await wait_for_signal(t.done, 2)
	assert_signal_emitted(t, "done")


func test_parameterised(p = use_parameters(params)) -> void:
	assert_eq(p.a + p.b, p.sum)


func test_scene_instance() -> void:
	var main := (load("res://scenes/main.tscn") as PackedScene).instantiate()
	add_child_autofree(main)
	var found := main.find_children("*", "Collectible", true, false)
	assert_eq(found.size(), 3)
