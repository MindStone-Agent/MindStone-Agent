class_name Player
extends CharacterBody2D
## The player: arrow keys move it.

const SPEED := 200.0


func _physics_process(_delta: float) -> void:
	var direction := Input.get_vector("ui_left", "ui_right", "ui_up", "ui_down")
	velocity = direction * SPEED
	move_and_slide()
