extends Node

## Exercises the account syncer against a stand-in for GameSpice Auth's client: what is
## sent, what is taken, and that a guest or a site without the endpoint costs nothing.

const AccountSync := preload("res://addons/gs_settings/runtime/gs_settings_account_sync.gd")
const Synced := preload("res://addons/gs_settings/runtime/gs_settings_synced.gd")
const SECTIONS := 7
const CHECKS := 41

var _passed := 0
var _failed := 0
var _section_count := 0


## The site: one document per account, and what it answers.
class Site:
	extends RefCounted
	var documents := {}
	var status := 200
	var garbled := false


class FakeAuth:
	extends Node
	signal signed_in(identity: Variant)
	signal signed_out()
	var site: Site
	var account := ""
	var gets := 0
	var puts := 0

	func is_signed_in() -> bool:
		return account != ""

	func account_key() -> String:
		return account

	func enter(who: String) -> void:
		account = who
		signed_in.emit(null)

	func leave() -> void:
		account = ""
		signed_out.emit()

	func get_app(_path: String, query: Dictionary = {}) -> GSResult:
		gets += 1
		var who := account
		await get_tree().process_frame
		if site.status != 200:
			return GSResult.failure(GSError.from_http(site.status, ""))
		assert(query["namespace"] == "shared")
		if site.garbled:
			return GSResult.success({"updated_at": 1})
		var doc: Dictionary = site.documents.get(who, {})
		return GSResult.success({"document": doc.duplicate(true), "updated_at": 1})

	func put_app(_path: String, body: Dictionary) -> GSResult:
		puts += 1
		var who := account
		await get_tree().process_frame
		site.documents[who] = JSON.parse_string(JSON.stringify(body["document"]))
		return GSResult.success({"updated_at": 2})


## A marker file that is there and cannot be read.
class UnreadableStore:
	extends GSSettingsStoreMemory

	func load_document(_namespace_id: StringName, _profile: StringName) -> GSResult:
		return GSResult.fail(GSError.CODE_IO, "unreadable")


## One computer: its own store, clock, auth client and syncer.
class Machine:
	extends RefCounted
	var auth: FakeAuth
	var sync: Node
	var manager: GSSettingsManager
	var store := GSSettingsStoreMemory.new()
	var now := 1000
	var heard: Array[String] = []


func _ready() -> void:
	GSLog.set_level(GSLog.Level.ERROR)
	print("gs-settings account sync self-test")
	await _test_first_sign_in()
	await _test_second_machine()
	await _test_other_account()
	await _test_failures()
	await _test_switch_in_flight()
	await _test_other_providers()
	await _test_gate()
	print("%d sections, %d passed, %d failed" % [_section_count, _passed, _failed])
	var whole := _section_count == SECTIONS and _passed + _failed == CHECKS
	if not whole:
		print("ERROR: %d of %d sections and %d of %d checks ran." % [
			_section_count, SECTIONS, _passed + _failed, CHECKS])
	get_tree().quit(0 if whole and _failed == 0 else 1)


func _section(title: String) -> void:
	_section_count += 1
	print("\n%s" % title)


func _check(condition: bool, what: String) -> void:
	if condition:
		_passed += 1
	else:
		_failed += 1
	print("  %s  %s" % ["PASS" if condition else "FAIL", what])


func _schema() -> GSSettingsSchema:
	var s := GSSettingsSchema.new()
	s.add(GSSettingsDef.number(&"master_volume", 0.8, 0.0, 1.0, &"audio"))
	s.add(GSSettingsDef.integer(&"fov", 90, 70, 120, &"video").with_scope(
		GSSettingsDef.Scope.SERVER_CLAMPED))
	s.add(GSSettingsDef.boolean(&"subtitles", true, &"gameplay").with_scope(
		GSSettingsDef.Scope.ACCOUNT))
	s.add(GSSettingsDef.number(&"sensitivity", 2.5, 0.1, 20.0, &"gameplay").with_scope(
		GSSettingsDef.Scope.ACCOUNT))
	s.add(GSSettingsDef.text(&"nickname", "", &"gameplay").with_scope(
		GSSettingsDef.Scope.ACCOUNT).as_private())
	return s


func _machine(site: Site, now: int) -> Machine:
	var m := Machine.new()
	m.now = now
	m.auth = FakeAuth.new()
	m.auth.site = site
	add_child(m.auth)
	m.sync = AccountSync.new()
	m.sync.marker_store = m.store
	m.sync.debounce_seconds = 60.0
	m.sync.clock = func() -> int: return m.now
	add_child(m.sync)
	m.sync._bind(m.auth)
	_start_manager(m)
	return m


func _start_manager(m: Machine) -> void:
	m.manager = GSSettingsManager.new()
	m.manager.schema = _schema()
	m.manager.local_store = m.store
	m.manager.app_namespace = &"suite"
	m.manager.shared_namespace = &"tmc_account"
	m.manager.register_as_service = false
	m.manager.clock = func() -> int: return m.now
	add_child(m.manager)
	m.manager.setup()
	m.manager.changed.connect(func(key: StringName, _v: Variant, why: StringName) -> void:
		m.heard.append("%s %s" % [key, why]))
	m.manager.set_meta(&"synced", Synced.join(m.manager, m.sync))


func _sign_in(m: Machine, who: String) -> void:
	m.auth.enter(who)
	await m.sync.sync()


func _retire(m: Machine) -> void:
	m.manager.free()
	m.sync.free()
	m.auth.free()


func _part(site: Site, who: String, section: String) -> Dictionary:
	return (site.documents.get(who, {}) as Dictionary).get(section, {})


func _test_first_sign_in() -> void:
	_section("first sign-in")
	var site := Site.new()
	var m := _machine(site, 1000)
	m.manager.set_value(&"sensitivity", 4.0)
	m.manager.set_value(&"fov", 100)
	m.manager.set_value(&"master_volume", 0.2)
	m.manager.set_value(&"nickname", "Ada")
	m.manager.flush()
	await m.sync.sync()
	_check(m.auth.gets == 0 and m.auth.puts == 0, "a guest's choices make no request")
	await _sign_in(m, "ada")
	var shared := _part(site, "ada", "settings/tmc_account")
	var own := _part(site, "ada", "settings/suite")
	_check(shared.get("sensitivity") == 4.0, "an account choice is sent under the shared namespace")
	_check(own.get("fov") == 100.0, "a server-clamped choice is sent under the game's own")
	_check(not shared.has("subtitles"), "a default nobody touched is not sent")
	_check(not JSON.stringify(site.documents).contains("master_volume"), "a device setting is not sent")
	_check(not JSON.stringify(site.documents).contains("nickname"), "nor a private one")
	_check(int(shared["_stamps"]["sensitivity"]) == 1000, "with the time it was chosen")
	var before := m.auth.gets
	m.manager.set_value(&"master_volume", 0.5)
	m.manager.flush()
	await m.sync.sync()
	_check(m.auth.gets == before, "a save that changes no account value makes no request")
	_retire(m)


func _test_second_machine() -> void:
	_section("second machine")
	var site := Site.new()
	site.documents["ada"] = {
		"settings/tmc_account": {"sensitivity": 4.0, "later_key": 7,
			"_stamps": {"sensitivity": 5000, "later_key": 9}},
		"settings/suite": {"fov": 300, "_stamps": {"fov": 5000}},
		"another_build": {"x": 1},
	}
	var m := _machine(site, 1000)
	m.manager.set_value(&"sensitivity", 9.0)
	m.manager.set_value(&"subtitles", false)
	m.manager.flush()
	m.heard.clear()
	await _sign_in(m, "ada")
	_check(is_equal_approx(m.manager.get_float(&"sensitivity"), 4.0), "a newer choice on the site wins")
	_check(m.heard.has("sensitivity account"), "and is announced as the account's")
	_check(m.manager.get_int(&"fov") == 120, "a value outside this build's range is corrected")
	_check(_part(site, "ada", "settings/tmc_account").get("subtitles") == false,
		"a choice the site lacks is sent in the same pass")
	_check(_part(site, "ada", "settings/tmc_account").get("later_key") == 7.0
		and _part(site, "ada", "another_build") == {"x": 1.0}, "keys and sections this build does not know are kept")
	m.manager.flush()
	var puts := m.auth.puts
	await m.sync.sync()
	_check(m.auth.puts == puts, "what was adopted is not sent back")
	m.now = 6000
	m.manager.set_value(&"sensitivity", 6.0)
	m.manager.flush()
	await m.sync.sync()
	_check(_part(site, "ada", "settings/tmc_account").get("sensitivity") == 6.0, "a later choice here goes up")
	m.manager.free()
	_start_manager(m)
	_check(is_equal_approx(m.manager.get_float(&"sensitivity"), 6.0)
		and m.manager.get_int(&"fov") == 120, "and both survive a restart")
	_retire(m)


func _test_other_account() -> void:
	_section("another account on this machine")
	var site := Site.new()
	site.documents["bob"] = {"settings/tmc_account": {"sensitivity": 1.0, "_stamps": {"sensitivity": 50}}}
	var m := _machine(site, 1000)
	m.manager.set_value(&"sensitivity", 4.0)
	m.manager.set_value(&"subtitles", false)
	m.manager.flush()
	await _sign_in(m, "ada")
	m.auth.leave()
	m.now = 2000
	await _sign_in(m, "bob")
	_check(is_equal_approx(m.manager.get_float(&"sensitivity"), 1.0), "the second account's older choice wins over the first one's")
	_check(not _part(site, "bob", "settings/tmc_account").has("subtitles"), "and the first one's choices are not uploaded to it")
	m.manager.flush()
	_check(is_equal_approx(m.manager.get_float(&"sensitivity"), 1.0), "the shared document on disk does not bring the old value back")
	m.now = 3000
	m.manager.set_value(&"subtitles", true)
	m.manager.set_value(&"subtitles", false)
	m.manager.flush()
	await m.sync.sync()
	_check(_part(site, "bob", "settings/tmc_account").get("subtitles") == false, "what the second account chooses is")
	_check(_part(site, "ada", "settings/tmc_account").get("sensitivity") == 4.0, "and the first account's document is untouched")
	_retire(m)


func _test_failures() -> void:
	_section("a site that refuses")
	var site := Site.new()
	site.status = 404
	var m := _machine(site, 1000)
	m.manager.set_value(&"sensitivity", 4.0)
	m.manager.flush()
	await _sign_in(m, "ada")
	await m.sync.sync()
	m.manager.set_value(&"sensitivity", 5.0)
	m.manager.flush()
	await m.sync.sync()
	_check(m.auth.gets == 1 and m.auth.puts == 0, "a site without the endpoint is asked once per sign-in")
	_check(is_equal_approx(m.manager.get_float(&"sensitivity"), 5.0), "and local settings go on working")
	site.status = 503
	await _sign_in(m, "ada")
	_check(m.auth.gets == 2, "a new sign-in asks again")
	_check(m.sync._timer.time_left > 30.0, "a failure that may pass is retried later, not at once")
	m.manager.saved.emit(GSResult.success())
	m.sync.debounce_seconds = 0.01
	m.sync.touched()
	_check(m.sync._timer.time_left > 30.0, "and a change does not cut the wait short")
	site.status = 200
	await m.sync.sync()
	_check(_part(site, "ada", "settings/tmc_account").get("sensitivity") == 5.0, "nothing chosen meanwhile is lost")
	m.now = 2000
	m.manager.set_value(&"sensitivity", 6.0)
	m.manager.flush()
	site.garbled = true
	var puts := m.auth.puts
	await m.sync.sync()
	_check(m.auth.puts == puts and _part(site, "ada", "settings/tmc_account").get("sensitivity") == 5.0,
		"an answer without a document is not an empty one: nothing is written over it")
	_check(m.sync._timer.time_left > 30.0, "and it is asked for again later")
	site.garbled = false
	await m.sync.sync()
	_check(_part(site, "ada", "settings/tmc_account").get("sensitivity") == 6.0, "after which the choice goes up")
	_retire(m)
	var other := _machine(Site.new(), 1000)
	other.manager.set_value(&"sensitivity", 4.0)
	other.manager.flush()
	other.sync.marker_store = UnreadableStore.new()
	other.now = 2000
	await _sign_in(other, "bob")
	_check(other.auth.puts == 0, "with an unreadable owner marker, old choices are not given to whoever signs in")
	_retire(other)
	await _test_corrupt_marker()


## The file store sets a corrupt file aside and answers empty, which is not "nobody has signed in here".
func _test_corrupt_marker() -> void:
	for text: String in ["{ not json", "[1, 2]"]:
		var m := _machine(Site.new(), 1000)
		m.manager.set_value(&"sensitivity", 4.0)
		m.manager.flush()
		var store := GSSettingsStoreFile.new("user://account_sync_marker_%d" % Time.get_ticks_usec())
		var _made := DirAccess.make_dir_recursive_absolute(store.directory)
		var path := store._path(m.sync.MARKER_NAMESPACE, m.sync.MARKER_PROFILE)
		var file := FileAccess.open(path, FileAccess.WRITE)
		file.store_string(text)
		file.close()
		m.sync.marker_store = store
		m.now = 2000
		await _sign_in(m, "bob")
		_check(m.auth.puts == 0, "a corrupt owner marker (%s) is not a first sign-in" % text)
		_retire(m)
		for left: String in DirAccess.get_files_at(store.directory):
			var _gone := DirAccess.remove_absolute(store.directory.path_join(left))
		var _dir := DirAccess.remove_absolute(store.directory)


func _test_switch_in_flight() -> void:
	_section("an answer for somebody who left")
	var site := Site.new()
	site.documents["ada"] = {"settings/tmc_account": {"sensitivity": 9.0, "_stamps": {"sensitivity": 9000}}}
	var m := _machine(site, 1000)
	m.auth.enter("ada")
	m.sync.sync()
	m.auth.leave()
	for i in 3:
		await get_tree().process_frame
	_check(m.auth.gets == 1 and is_equal_approx(m.manager.get_float(&"sensitivity"), 2.5), "is not adopted")
	_check(m.auth.puts == 0, "and nothing is written")
	_retire(m)


func _test_other_providers() -> void:
	_section("another provider in the same document")
	var site := Site.new()
	var m := _machine(site, 1000)
	var held := {"values": {"arena": {"primary": &"rifle", "slots": 2}}, "stamps": {"arena": 700}}
	var taken := []
	m.manager.set_value(&"sensitivity", 4.0)
	m.sync.provide("loadouts", func() -> Dictionary: return held,
		func(values: Dictionary, stamps: Dictionary) -> void: taken.append([values, stamps]))
	await _sign_in(m, "ada")
	_check(_part(site, "ada", "loadouts").get("arena") == {"primary": "rifle", "slots": 2.0}
		and _part(site, "ada", "settings/tmc_account").has("sensitivity"), "both are written")
	var puts := m.auth.puts
	await _sign_in(m, "ada")
	_check(m.auth.puts == puts and taken.is_empty(), "a dictionary that came back through JSON is the same one")
	site.documents["ada"]["loadouts"] = {"arena": {"primary": "smg"}, "_stamps": {"arena": 800}}
	await _sign_in(m, "ada")
	_check(taken == [[{"arena": {"primary": "smg"}}, {"arena": 800}]], "a newer one is handed over with its time")
	_retire(m)


func _test_gate() -> void:
	_section("which managers join")
	var scratch := GSSettingsManager.new()
	scratch.schema = _schema()
	scratch.local_store = GSSettingsStoreFile.new(GSSettingsScratch.use("account_sync"))
	scratch.register_as_service = false
	add_child(scratch)
	scratch.setup()
	_check(scratch._synced == null and not GSRegistry.has(AccountSync.SERVICE),
		"a scratch directory stays out of it")
	var real := GSSettingsManager.new()
	real.schema = _schema()
	real.persist = false
	real.local_store = GSSettingsStoreFile.new("user://account_sync_suite")
	real.register_as_service = false
	add_child(real)
	real.setup()
	_check(real._synced == null, "so does a manager that does not persist")
	real.persist = true
	real.setup()
	await get_tree().process_frame
	var node := GSRegistry.get_node_service(AccountSync.SERVICE)
	_check(real._synced != null and node != null and node.is_inside_tree(),
		"a game's own manager joins with nothing for the game to do")
	scratch.free()
	real.free()
	node.free()
