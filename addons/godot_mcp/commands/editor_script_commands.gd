@tool
class_name MCPEditorScriptCommands
extends MCPBaseCommandProcessor

func process_command(client_id: int, command_type: String, params: Dictionary, command_id: String) -> bool:
	match command_type:
		"execute_editor_script":
			_execute_editor_script(client_id, params, command_id)
			return true
	return false  # Command not handled

func _execute_editor_script(client_id: int, params: Dictionary, command_id: String) -> void:
	var code = params.get("code", "")
	
	# Validation
	if code.is_empty():
		return _send_error(client_id, "Code cannot be empty", command_id)
	
	# Create a temporary script node to execute the code
	var script_node := Node.new()
	script_node.name = "EditorScriptExecutor"
	add_child(script_node)
	
	# Create a temporary script
	var script = GDScript.new()
	
	var output = []
	var error_message = ""
	var execution_result = null
	
	# Replace print() calls with custom_print() in the user code
	var modified_code = _replace_print_calls(code)
	
	# Use consistent tab indentation in the template
	var script_content = """@tool
extends Node

signal execution_completed

# Variable to store the result
var result = null
var _output_array = []
var _error_message = ""
var _completed = false
var _parent

# Custom print function that stores output in the array
func custom_print(values):
	# Convert array of values to a single string
	var output_str = ""
	if values is Array:
		for i in range(values.size()):
			if i > 0:
				output_str += " "
			output_str += str(values[i])
	else:
		output_str = str(values)
		
	_output_array.append(output_str)
	print(output_str)  # Still print to the console for debugging

func run():
	print("Executing script... ready func")
	_parent = get_parent()
	var scene = get_tree().edited_scene_root
	
	# Execute the provided code
	var err = _execute_code()
	
	# If there was an error, store it
	if err != OK:
		_error_message = "Failed to execute script with error: " + str(err)
	
	# Signal that execution is complete
	execution_completed.emit()

func _execute_code():
	# USER CODE START
{user_code}
	# USER CODE END
	# Marker reached only if the user code ran to completion without a runtime error
	_completed = true
	return OK
"""
	
	# Process the user code to ensure consistent indentation
	# This helps prevent "mixed tabs and spaces" errors
	var processed_lines = []
	var lines = modified_code.split("\n")
	for line in lines:
		# Replace any spaces at the beginning with tabs
		var processed_line = line
		
		# If line starts with spaces, replace with a tab
		var space_count = 0
		for i in range(line.length()):
			if line[i] == " ":
				space_count += 1
			else:
				break
		
		# If we found spaces at the beginning, replace with tabs
		if space_count > 0:
			# Create tabs based on space count (e.g., 4 spaces = 1 tab)
			var tabs = ""
			for _i in range(space_count / 4): # Integer division
				tabs += "\t"
			processed_line = tabs + line.substr(space_count)
			
		processed_lines.append(processed_line)
	
	var indented_code = ""
	for line in processed_lines:
		indented_code += "\t" + line + "\n"
	
	script_content = script_content.replace("{user_code}", indented_code)
	script.source_code = script_content
	
	# Check for script errors during parsing
	var error = script.reload()
	if error != OK:
		remove_child(script_node)
		script_node.queue_free()
		return _send_error(client_id, "Script parsing error: " + str(error), command_id)
	
	# Assign the script to the node
	script_node.set_script(script)
	
	# Connect to the execution_completed signal
	script_node.connect("execution_completed", _on_script_execution_completed.bind(script_node, client_id, command_id))

	script_node.run()


# Signal handler for when script execution completes
func _on_script_execution_completed(script_node: Node, client_id: int, command_id: String) -> void:
	# Collect results safely by checking if properties exist
	var execution_result = script_node.get("result")
	var output = script_node._output_array
	var error_message = script_node._error_message
	var completed = script_node.get("_completed")

	# If the user code never reached the completion marker, it was aborted partway
	# through — almost always a GDScript runtime error (null instance access,
	# invalid index, type mismatch, etc.). Surface that instead of a silent success.
	if error_message.is_empty() and not completed:
		error_message = "Script did not run to completion — likely a runtime error (e.g. accessing a null instance, invalid index, or wrong node path). Check the Godot editor Output/Debugger panel for the exact error."

	# Clean up
	remove_child(script_node)
	script_node.queue_free()
	
	# On error, report it through the error channel so the client actually sees it
	# (a success response with an "error" field is silently ignored downstream).
	if not error_message.is_empty():
		# Preserve any output the script produced before it failed.
		if output is Array and not output.is_empty():
			error_message += "\nPartial output before failure:\n" + "\n".join(output)
		return _send_error(client_id, error_message, command_id)

	# Build the success response
	var result_data = {
		"success": true,
		"output": output
	}

	if execution_result != null:
		result_data["result"] = execution_result

	_send_success(client_id, result_data, command_id)

# Replace print() calls with custom_print() in the user code.
# A simple regex can't handle arguments that themselves contain parentheses
# (e.g. print("x=", str(2 + 2)) or print(node.get_class())), so we scan the
# source manually, tracking paren depth and string literals to find the call's
# real closing parenthesis.
func _replace_print_calls(code: String) -> String:
	var result = ""
	var i = 0
	var n = code.length()
	while i < n:
		if _is_print_call_at(code, i):
			# Skip whitespace between "print" and "("
			var open_paren = i + 5
			while open_paren < n and (code[open_paren] == " " or code[open_paren] == "\t"):
				open_paren += 1
			var close_paren = _find_matching_paren(code, open_paren)
			if close_paren != -1:
				var args = code.substr(open_paren + 1, close_paren - open_paren - 1)
				result += "custom_print([" + args + "])"
				i = close_paren + 1
				continue
		result += code[i]
		i += 1
	return result

# Returns true if a standalone `print` call token starts at index i.
# Guards against matching identifiers like myprint(), node.print() or print_debug().
func _is_print_call_at(code: String, i: int) -> bool:
	if i + 5 > code.length():
		return false
	if code.substr(i, 5) != "print":
		return false
	# The character before must be a boundary (not part of an identifier / not a member access)
	if i > 0 and _is_identifier_char(code[i - 1]):
		return false
	if i > 0 and code[i - 1] == ".":
		return false
	# Find the next non-whitespace char; it must be "(" and the char right after
	# "print" must not continue an identifier (catches printraw/printt/print_debug).
	var j = i + 5
	if j < code.length() and _is_identifier_char(code[j]):
		return false
	while j < code.length() and (code[j] == " " or code[j] == "\t"):
		j += 1
	return j < code.length() and code[j] == "("

func _is_identifier_char(c: String) -> bool:
	return (c >= "a" and c <= "z") or (c >= "A" and c <= "Z") or (c >= "0" and c <= "9") or c == "_"

# Given the index of an opening "(", return the index of its matching ")",
# accounting for nested parentheses and string literals. Returns -1 if unbalanced.
func _find_matching_paren(code: String, open_index: int) -> int:
	var depth = 0
	var i = open_index
	var n = code.length()
	var in_string = false
	var string_char = ""
	while i < n:
		var c = code[i]
		if in_string:
			if c == "\\":
				i += 2  # skip escaped char
				continue
			if c == string_char:
				in_string = false
		elif c == "\"" or c == "'":
			in_string = true
			string_char = c
		elif c == "(":
			depth += 1
		elif c == ")":
			depth -= 1
			if depth == 0:
				return i
		i += 1
	return -1
