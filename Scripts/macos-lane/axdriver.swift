import Cocoa

func attr(_ e: AXUIElement, _ key: String) -> CFTypeRef? {
	var v: CFTypeRef?
	guard AXUIElementCopyAttributeValue(e, key as CFString, &v) == .success else { return nil }
	return v
}

struct Node {
	let element: AXUIElement
	let role: String
	let title: String
	let desc: String
	let value: String
	let depth: Int
}

func walk(_ element: AXUIElement, _ depth: Int, _ out: inout [Node], _ maxDepth: Int) {
	if depth > maxDepth { return }
	let role = attr(element, kAXRoleAttribute) as? String ?? ""
	let title = attr(element, kAXTitleAttribute) as? String ?? ""
	let desc = attr(element, kAXDescriptionAttribute) as? String ?? ""
	var value = ""
	if let v = attr(element, kAXValueAttribute) {
		if let s = v as? String { value = s }
		else if let n = v as? NSNumber { value = n.stringValue }
	}
	out.append(Node(element: element, role: role, title: title, desc: desc, value: value, depth: depth))
	if let children = attr(element, kAXChildrenAttribute) as? [AXUIElement] {
		for child in children { walk(child, depth + 1, &out, maxDepth) }
	}
}

func tree(_ app: AXUIElement) -> [Node] {
	var out: [Node] = []
	if let windows = attr(app, kAXWindowsAttribute) as? [AXUIElement] {
		for w in windows { walk(w, 0, &out, 60) }
	}
	if out.isEmpty, let children = attr(app, kAXChildrenAttribute) as? [AXUIElement] {
		for c in children { walk(c, 0, &out, 60) }
	}
	return out
}

func names(_ n: Node) -> [String] {
	var out: [String] = []
	for s in [n.title, n.desc, n.value] where !s.isEmpty { out.append(s) }
	return out
}

func findExact(_ nodes: [Node], _ name: String) -> Node? {
	for n in nodes where names(n).contains(name) { return n }
	return nil
}

func press(_ n: Node) -> Bool {
	AXUIElementPerformAction(n.element, kAXPressAction as CFString) == .success
}

let args = CommandLine.arguments
guard args.count >= 3, let pid = pid_t(args[1]) else {
	fputs("usage: axdriver PID wait|click|clickprefix|value|dump NAME [timeout]\n", stderr)
	exit(2)
}
let cmd = args[2]
let name = args.count >= 4 ? args[3] : ""
let timeout = args.count >= 5 ? Double(args[4]) ?? 15 : 15
let app = AXUIElementCreateApplication(pid)

if cmd == "handler" {
	guard let url = URL(string: name), let appURL = NSWorkspace.shared.urlForApplication(toOpen: url) else {
		print("no-handler")
		exit(1)
	}
	print(appURL.resolvingSymlinksInPath().path)
	exit(0)
}

switch cmd {
case "dump":
	for n in tree(app) {
		let pad = String(repeating: "  ", count: min(n.depth, 20))
		print("\(pad)\(n.role) title=\(n.title.debugDescription) desc=\(n.desc.debugDescription) value=\(n.value.debugDescription)")
	}
case "wait":
	let deadline = Date().addingTimeInterval(timeout)
	while Date() < deadline {
		if findExact(tree(app), name) != nil { print("found"); exit(0) }
		usleep(400000)
	}
	print("not-found")
	exit(1)
case "click", "clickprefix":
	let deadline = Date().addingTimeInterval(timeout)
	while Date() < deadline {
		let nodes = tree(app)
		var hit: Node?
		if cmd == "click" {
			hit = findExact(nodes, name)
		} else {
			hit = nodes.first(where: { names($0).contains(where: { $0.hasPrefix(name) }) })
		}
		if let h = hit {
			if press(h) { print("clicked"); exit(0) }
			print("press-failed")
			exit(1)
		}
		usleep(400000)
	}
	print("not-found")
	exit(1)
case "value":
	let deadline = Date().addingTimeInterval(timeout)
	while Date() < deadline {
		if let h = findExact(tree(app), name) {
			print(h.value)
			exit(0)
		}
		usleep(400000)
	}
	print("not-found")
	exit(1)
default:
	fputs("unknown command\n", stderr)
	exit(2)
}
