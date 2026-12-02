-- axdriver: drive the RooSync app through the macOS accessibility tree.
-- usage: osascript axdriver.applescript <command> [args...]
-- commands: dump | click <name> | clickprefix <prefix> | type <field> <text> | wait_text <text> <secs> | wait_window <secs> | value_of <name>
on run argv
	set cmd to item 1 of argv
	if cmd is "wait_window" then
		set secs to (item 2 of argv) as integer
		repeat secs * 2 times
			tell application "System Events"
				if (exists process "roosync") then
					try
						if (exists window 1 of process "roosync") then
							return "window"
						end if
					end try
				end if
			end tell
			delay 0.5
		end repeat
		return "no-window"
	end if
	tell application "System Events"
		if not (exists process "roosync") then return "no-app"
	end tell
	if cmd is "dump" then
		return my dumpTree()
	else if cmd is "click" then
		return my clickNamed(item 2 of argv, false)
	else if cmd is "clickprefix" then
		return my clickNamed(item 2 of argv, true)
	else if cmd is "type" then
		return my typeInto(item 2 of argv, item 3 of argv)
	else if cmd is "wait_text" then
		set secs to (item 3 of argv) as integer
		repeat secs * 2 times
			if my textPresent(item 2 of argv) then return "found"
			delay 0.5
		end repeat
		return "not-found"
	else if cmd is "value_of" then
		return my valueOf(item 2 of argv)
	end if
	return "unknown-command"
end run

on allElements()
	tell application "System Events" to tell process "roosync"
		try
			return entire contents of window 1
		on error
			return {}
		end try
	end tell
end allElements

on dumpTree()
	set out to ""
	repeat with el in my allElements()
		try
			tell application "System Events"
				set cn to name of el
				if cn is missing value then set cn to ""
				set cl to class of el as text
				set out to out & cl & "|" & cn & linefeed
			end tell
		end try
	end repeat
	return out
end dumpTree

on textPresent(txt)
	repeat with el in my allElements()
		try
			tell application "System Events"
				set cn to name of el
				if cn is not missing value and cn contains txt then return true
				set v to value of el
				if v is not missing value and (v as text) contains txt then return true
			end tell
		end try
	end repeat
	return false
end textPresent

on activateApp()
	tell application "System Events"
		try
			set frontmost of process "roosync" to true
		end try
	end tell
	delay 0.3
end activateApp

on clickNamed(nm, usePrefix)
	my activateApp()
	repeat with el in my allElements()
		try
			tell application "System Events"
				set cn to name of el
				if cn is not missing value then
					set hit to false
					if usePrefix then
						if cn starts with nm then set hit to true
					else
						if cn is nm then set hit to true
					end if
					if hit then
						try
							click el
							return "clicked"
						end try
						-- fallback: coordinate click at the element centre
						try
							set p to position of el
							set sz to size of el
							set x to (item 1 of p) + ((item 1 of sz) / 2)
							set y to (item 2 of p) + ((item 2 of sz) / 2)
							my mouseClick(x, y)
							return "clicked-xy"
						end try
						return "unclickable"
					end if
				end if
			end tell
		end try
	end repeat
	return "not-found"
end clickNamed

on mouseClick(x, y)
	tell application "System Events"
		-- System Events cannot emit raw clicks; use cliclick-style fallback through python CGEvent if present
	end tell
	do shell script "/usr/bin/python3 -c \"import sys; sys.exit(0)\" 2>/dev/null; /usr/bin/osascript -l JavaScript -e 'ObjC.import(\"Quartz\"); var p=CGPointMake(" & x & "," & y & "); var dn=CGEventCreateMouseEvent(null,kCGEventLeftMouseDown,p,0); CGEventPost(kCGHIDEventTap,dn); var up=CGEventCreateMouseEvent(null,kCGEventLeftMouseUp,p,0); CGEventPost(kCGHIDEventTap,up);' 2>/dev/null"
end mouseClick

on typeInto(field, txt)
	my activateApp()
	repeat with el in my allElements()
		try
			tell application "System Events"
				set cn to name of el
				if cn is not missing value and cn contains field then
					try
						set value of el to txt
						return "typed"
					end try
					click el
					delay 0.4
					keystroke txt
					return "typed"
				end if
			end tell
		end try
	end repeat
	return "no-field"
end typeInto

on valueOf(nm)
	repeat with el in my allElements()
		try
			tell application "System Events"
				set cn to name of el
				if cn is not missing value and cn contains nm then
					set v to value of el
					if v is missing value then return ""
					return v as text
				end if
			end tell
		end try
	end repeat
	return "not-found"
end valueOf
