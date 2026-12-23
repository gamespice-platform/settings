extends Node

## Keeps the signed-in player's settings, and what a game registers, in the site account.
## Loaded by path, no class_name; without `put_app` on `gs_auth_client`, or signed out, silent.
## Document, rules and limits: docs/design.md, "The site account".

const SCRIPT_PATH := "res://addons/gs_settings/runtime/gs_settings_account_sync.gd"
const SERVICE := &"gs_account_sync"
const AUTH_SERVICE := &"gs_auth_client"
const CHANNEL := "settings"

const ENDPOINT := "settings"
## The site lets a game write its own namespace or this one.
const NAMESPACE := "shared"
const STAMPS_KEY := "_stamps"
## A value with no stamp was chosen by a build that kept none: older than any stamped one.
const UNSTAMPED := 1
## The site refuses 64 KiB.
const MAX_BYTES := 60 * 1024
const MAX_RETRY_SECONDS := 900.0

const MARKER_NAMESPACE := &"gs_account_sync"
const MARKER_PROFILE := &"local"

## Quiet time after a change before it is sent.
var debounce_seconds := 3.0
## The first wait after a failure that may pass; it doubles up to [constant MAX_RETRY_SECONDS].
var retry_seconds := 60.0
## Which account this machine's saved values belong to. A file unless a suite sets it.
var marker_store: GSSettingsStore = null
## Unix milliseconds, for a suite.
var clock: Callable = Callable()

var _providers: Array[Dictionary] = []
var _auth: Object = null
var _timer: Timer = null
var _wanted_wait := -1.0

var _remote: Dictionary = {}
# The account `_remote` was read for, or "".
var _pulled_for := ""
# The account the marker was checked for, and the time before which local stamps are
# another account's.
var _marked_for := ""
var _since := 0
var _blocked := false
var _busy := false
var _again := false
var _backoff := 0.0
var _not_before_ms := 0


## The process's one syncer, made and added to the tree's root on first use.
static func ensure() -> Node:
	var live := GSRegistry.get_node_service(SERVICE)
	if live != null:
		return live
	var tree := Engine.get_main_loop() as SceneTree
	if tree == null or tree.root == null:
		return null
	var made: Node = (load(SCRIPT_PATH) as GDScript).new()
	made.name = "GSAccountSync"
	GSRegistry.register(SERVICE, made)
	tree.root.add_child.call_deferred(made)
	return made


## Adds a [param section]: [param read] returns `{"values": {key: value}, "stamps": {key: ms}}`,
## [param adopt] takes the same two dictionaries with only the keys the account has newer.
## A provider whose object is freed is dropped.
func provide(section: String, read: Callable, adopt: Callable) -> void:
	var provider: Dictionary = {"section": section, "read": read, "adopt": adopt}
	_providers.append(provider)
	var account := _account()
	if account != "" and account == _pulled_for:
		_adopt(provider)
	touched()


## Something a provider reads has changed: sends it once it has been quiet for a moment.
func touched() -> void:
	if not _blocked and _account() != "":
		_schedule(debounce_seconds)


## Reads the account's document, adopts what is newer there and writes what is newer here.
func sync() -> void:
	if _busy:
		_again = true
		return
	_busy = true
	_again = true
	while _again:
		_again = false
		await _sync_once()
	_busy = false


func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	_timer = Timer.new()
	_timer.one_shot = true
	_timer.timeout.connect(sync)
	add_child(_timer)
	if marker_store == null:
		marker_store = GSSettingsStoreFile.new()
	GSRegistry.signals().service_registered.connect(_on_service)
	_bind(GSRegistry.get_service(AUTH_SERVICE))
	if _wanted_wait >= 0.0:
		_schedule(_wanted_wait)


func _exit_tree() -> void:
	var bus := GSRegistry.signals()
	if bus.service_registered.is_connected(_on_service):
		bus.service_registered.disconnect(_on_service)


func _on_service(service: StringName, instance: Object) -> void:
	if service == AUTH_SERVICE:
		_bind(instance)


func _bind(auth: Object) -> void:
	if auth == null or auth == _auth:
		return
	for method: StringName in [&"is_signed_in", &"account_key", &"get_app", &"put_app"]:
		if not auth.has_method(method):
			return
	if is_instance_valid(_auth):
		_auth.disconnect(&"signed_in", _on_signed_in)
		_auth.disconnect(&"signed_out", _on_signed_out)
	_auth = auth
	auth.connect(&"signed_in", _on_signed_in)
	auth.connect(&"signed_out", _on_signed_out)
	_on_signed_in(null)


func _on_signed_in(_identity: Variant) -> void:
	_forget()
	if _account() != "":
		_schedule(0.05)


func _on_signed_out() -> void:
	_forget()


func _forget() -> void:
	_remote = {}
	_pulled_for = ""
	_marked_for = ""
	_blocked = false
	_backoff = 0.0
	_not_before_ms = 0


func _account() -> String:
	if not is_instance_valid(_auth) or not _auth.call(&"is_signed_in"):
		return ""
	return str(_auth.call(&"account_key"))


func _schedule(seconds: float) -> void:
	var wait := maxf(seconds, (_not_before_ms - Time.get_ticks_msec()) / 1000.0)
	if _timer == null or not _timer.is_inside_tree():
		_wanted_wait = wait
		return
	_timer.start(maxf(wait, 0.01))


func _sync_once() -> void:
	var account := _account()
	if account == "" or _blocked or not is_inside_tree():
		return
	_note_owner(account)
	# Most saves change nothing the account keeps, so they cost no request.
	if _pulled_for == account and _outgoing().is_empty():
		return

	var got: GSResult = await _auth.call(&"get_app", ENDPOINT, {"namespace": NAMESPACE})
	if not _still(account):
		return
	if not got.ok:
		_failed(got)
		return
	var answer: Dictionary = got.value if got.value is Dictionary else {}
	if not answer.get("document") is Dictionary:
		# Not an empty account: writing now would replace a document that was never read.
		_failed(GSResult.fail(GSError.CODE_PARSE, "The site sent no account document."))
		return
	_remote = answer["document"]
	_pulled_for = account
	for provider in _live_providers():
		_adopt(provider)

	var doc := _outgoing()
	if doc.is_empty():
		_backoff = 0.0
		return
	if JSON.stringify(doc).to_utf8_buffer().size() > MAX_BYTES:
		GSLog.debug(CHANNEL, "account document too large to send", {})
		_blocked = true
		return
	var put: GSResult = await _auth.call(
		&"put_app", ENDPOINT, {"namespace": NAMESPACE, "document": doc}
	)
	if not _still(account):
		return
	if not put.ok:
		_failed(put)
		return
	_remote = doc
	_backoff = 0.0


# Whether the account a request was made for is still the one signed in.
func _still(account: String) -> bool:
	return is_inside_tree() and _account() == account


func _failed(res: GSResult) -> void:
	var status := res.error.http_status
	GSLog.debug(CHANNEL, "account settings not synchronised", {
		"why": res.error.message, "status": status,
	})
	# A refusal repeats: a site without the endpoint, or a token that may not use it.
	if status >= 400 and status < 500 and status != 408 and status != 429:
		_blocked = true
		return
	_backoff = clampf(_backoff * 2.0, retry_seconds, MAX_RETRY_SECONDS)
	var wait := maxf(_backoff, res.error.retry_after)
	_not_before_ms = Time.get_ticks_msec() + int(wait * 1000.0)
	_schedule(wait)


func _live_providers() -> Array[Dictionary]:
	var live: Array[Dictionary] = []
	for provider in _providers:
		if (provider["read"] as Callable).is_valid() and (provider["adopt"] as Callable).is_valid():
			live.append(provider)
	_providers = live
	return live


# Hands a provider the keys whose account copy is at least as new as this machine's. A tie
# goes to the account, so two machines agree.
func _adopt(provider: Dictionary) -> void:
	var section := _section(_remote, provider["section"])
	if section.is_empty():
		return
	var theirs := _section(section, STAMPS_KEY)
	var local: Dictionary = (provider["read"] as Callable).call()
	var mine: Dictionary = local["values"]
	var values := {}
	var stamps := {}
	for key: String in section:
		if key == STAMPS_KEY:
			continue
		var stamp := int(theirs.get(key, UNSTAMPED))
		var raw := int((local["stamps"] as Dictionary).get(key, 0))
		if stamp < _own_stamp(raw):
			continue
		if mine.has(key) and _alike(mine[key], section[key]):
			continue
		values[key] = section[key]
		# Past the local stamp even when that one was another account's, or the copy on disk
		# would win the value straight back.
		stamps[key] = stamp if stamp > raw else raw + 1
	if not values.is_empty():
		(provider["adopt"] as Callable).call(values, stamps)


# The document with this machine's newer choices in it, or {} when it has none.
func _outgoing() -> Dictionary:
	var doc := _remote.duplicate(true)
	var due := false
	for provider in _live_providers():
		var name_of: String = provider["section"]
		var section := _section(doc, name_of)
		var theirs := _section(section, STAMPS_KEY)
		var local: Dictionary = (provider["read"] as Callable).call()
		var mine: Dictionary = local["values"]
		for key: String in mine:
			var stamp := _own_stamp(int((local["stamps"] as Dictionary).get(key, 0)))
			var known := section.has(key)
			var their_stamp := int(theirs.get(key, UNSTAMPED)) if known else 0
			if stamp <= their_stamp or (known and _alike(mine[key], section[key])):
				continue
			section[key] = _plain(mine[key])
			theirs[key] = stamp
			section[STAMPS_KEY] = theirs
			doc[name_of] = section
			due = true
	return doc if due else {}


# A stamp from before this account took the machine over is somebody else's choice.
func _own_stamp(raw: int) -> int:
	return raw if raw > _since else 0


# Records whose values this machine holds. The first account to sign in owns what was chosen
# as a guest; a later one starts from its own document, and never uploads the last one's.
func _note_owner(account: String) -> void:
	if _marked_for == account:
		return
	_marked_for = account
	_since = 0
	var owner_id := account.sha256_text()
	var res := marker_store.load_document(MARKER_NAMESPACE, MARKER_PROFILE)
	var marker: Dictionary = res.value if res.ok and res.value is Dictionary else {}
	if str(marker.get("owner", "")) == owner_id:
		_since = int(marker.get("since", 0))
		return
	# A marker that cannot be read may name somebody else, so it is not a first sign-in.
	if not res.ok or marker_store.unreadable or marker.has("owner"):
		_since = _now_ms()
	if marker_store.writable():
		marker_store.save_document(
			MARKER_NAMESPACE, MARKER_PROFILE, {"owner": owner_id, "since": _since}
		)


func _now_ms() -> int:
	if clock.is_valid():
		return int(clock.call())
	return int(Time.get_unix_time_from_system() * 1000.0)


static func _section(doc: Dictionary, key: String) -> Dictionary:
	return doc[key] if doc.get(key) is Dictionary else {}


# As it comes back from the site: JSON has one number type and one text type.
static func _plain(value: Variant) -> Variant:
	if value is Dictionary or value is Array:
		return JSON.parse_string(JSON.stringify(value))
	return value


static func _alike(a: Variant, b: Variant) -> bool:
	if typeof(a) == TYPE_FLOAT and typeof(b) == TYPE_FLOAT:
		return is_equal_approx(a, b)
	return GSValue.same(_plain(a), _plain(b))
