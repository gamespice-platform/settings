extends RefCounted

## A [GSSettingsManager]'s part in the account document. Account keys go under the shared
## namespace, one copy for every game; server-clamped ones (a field of view) under the game's own.
## Device keys and private ones never leave the machine.

const SCRIPT_PATH := "res://addons/gs_settings/runtime/gs_settings_synced.gd"
const AccountSync := preload("gs_settings_account_sync.gd")
const SECTION_PREFIX := "settings/"

var _manager: GSSettingsManager = null
var _sync: Node = null
var _keys: Dictionary = {}


## Joins [param manager] to the syncer, or returns null when it keeps nothing worth sending:
## a preview, a suite's scratch directory, a store that is not this machine's.
static func attach(manager: GSSettingsManager) -> RefCounted:
	var store := manager.local_store as GSSettingsStoreFile
	if not manager.cloud_sync or not manager.persist or store == null:
		return null
	if GSSettingsScratch.is_scratch(store.directory):
		return null
	return join(manager, AccountSync.ensure())


## Joins [param manager] to [param sync] whatever its store is.
static func join(manager: GSSettingsManager, sync: Node) -> RefCounted:
	if sync == null:
		return null
	var made: RefCounted = (load(SCRIPT_PATH) as GDScript).new()
	made.call(&"_start", manager, sync)
	return made


func _start(manager: GSSettingsManager, sync: Node) -> void:
	_manager = manager
	_sync = sync
	var own := String(manager.app_namespace)
	var shared := String(manager.shared_namespace)
	_collect(GSSettingsDef.Scope.ACCOUNT, shared if shared != "" else own)
	_collect(GSSettingsDef.Scope.SERVER_CLAMPED, own)
	manager.saved.connect(_on_saved)
	for section: String in _keys:
		sync.call(&"provide", section, _read.bind(section), _adopt)


func _collect(scope: GSSettingsDef.Scope, ns: String) -> void:
	for key in _manager.schema.keys_in_scope(scope):
		if _manager.schema.find(key).private:
			continue
		var section := SECTION_PREFIX + ns
		if not _keys.has(section):
			_keys[section] = PackedStringArray()
		_keys[section].append(String(key))


func _read(section: String) -> Dictionary:
	var values := {}
	var stamps := {}
	if not is_instance_valid(_manager):
		return {"values": values, "stamps": stamps}
	for key: String in _keys[section]:
		values[key] = _manager.chosen_value(key)
		stamps[key] = _manager.chosen_at(key)
	return {"values": values, "stamps": stamps}


func _adopt(values: Dictionary, stamps: Dictionary) -> void:
	if not is_instance_valid(_manager):
		return
	for key: String in values:
		_manager.adopt_value(key, values[key], int(stamps.get(key, 0)))


func _on_saved(_res: GSResult) -> void:
	if is_instance_valid(_sync):
		_sync.call(&"touched")
