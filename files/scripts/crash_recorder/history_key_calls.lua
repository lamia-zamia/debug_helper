-- Bindings that create, destroy or restructure game objects. Their effects are often deferred, so the
-- recorder keeps them far longer than routine calls. Leave out anything scripts call many times per frame.
-- Removals get their own list so that spawning cannot push them out.
local REMOVAL, CHANGE = 0, 1

return {
	EntityKill = REMOVAL,
	EntityRemoveComponent = REMOVAL,
	EntityRemoveFromParent = REMOVAL,
	EntityConvertToMaterial = REMOVAL,
	GameKillInventoryItem = REMOVAL,
	GameDestroyInventoryItems = REMOVAL,
	PhysicsRemoveJoints = REMOVAL,
	PolymorphTableRemoveEntity = REMOVAL,
	GuiDestroy = REMOVAL,

	EntityLoad = CHANGE,
	EntityLoadCameraBound = CHANGE,
	EntityLoadEndGameItem = CHANGE,
	EntityLoadToEntity = CHANGE,
	EntityCreateNew = CHANGE,
	EntityAddChild = CHANGE,
	EntityAddComponent = CHANGE,
	EntityAddComponent2 = CHANGE,
	EntityInflictDamage = CHANGE,

	LoadEntityToStash = CHANGE,
	LoadGameEffectEntityTo = CHANGE,
	GetGameEffectLoadTo = CHANGE,
	LoadPixelScene = CHANGE,
	LoadRagdoll = CHANGE,
	LoadBackgroundSprite = CHANGE,
	CreateItemActionEntity = CHANGE,
	SpawnActionItem = CHANGE,
	SpawnApparition = CHANGE,
	SpawnStash = CHANGE,

	GameDropAllItems = CHANGE,
	GameDropPlayerInventoryItems = CHANGE,
	GamePickUpInventoryItem = CHANGE,
	GameShootProjectile = CHANGE,
	GameTriggerGameOver = CHANGE,
	GameOnCompleted = CHANGE,
	GameDoEnding2 = CHANGE,

	PhysicsAddBodyCreateBox = CHANGE,
	PhysicsAddBodyImage = CHANGE,
	PhysicsAddJoint = CHANGE,
	PhysicsBody2InitFromComponents = CHANGE,
	PhysicsSetStatic = CHANGE,

	PolymorphTableAddEntity = CHANGE,
	PolymorphTableSet = CHANGE,

	BiomeMapLoad = CHANGE,
	BiomeMapLoad_KeepPlayer = CHANGE,
	BiomeMapLoadImage = CHANGE,
	BiomeMapLoadImageCropped = CHANGE,
	BiomeMapSetSize = CHANGE,
	ConvertEverythingToGold = CHANGE,
	ConvertMaterialEverywhere = CHANGE,
	ConvertMaterialOnAreaInstantly = CHANGE,
	GameCutThroughWorldVertical = CHANGE,
	LooseChunk = CHANGE,
	SetWorldSeed = CHANGE,

	GuiCreate = CHANGE,
}
