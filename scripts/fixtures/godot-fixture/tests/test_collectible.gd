extends GutTest
## A collectible tells its listeners when it is collected.


func test_collect_emits_collected() -> void:
	var collectible := Collectible.new()
	add_child_autofree(collectible)
	watch_signals(collectible)
	collectible.collect()
	assert_signal_emitted(collectible, "collected")
