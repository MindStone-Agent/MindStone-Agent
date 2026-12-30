class_name Collectible
extends Area2D
## Something the player picks up. It tells anyone listening with `collected`, then goes away.

signal collected


func _ready() -> void:
	body_entered.connect(_on_body_entered)


func collect() -> void:
	collected.emit()


func _on_body_entered(_body: Node2D) -> void:
	collect()
	queue_free()
