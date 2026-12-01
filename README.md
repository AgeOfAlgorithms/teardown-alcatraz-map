# Alcatraz - the cellhouse, with every lever working

![Alcatraz](preview.jpg)

On the Steam Workshop: [Alcatraz](https://steamcommunity.com/sharedfiles/filedetails/?id=3849008770)

The main cellhouse of the Alcatraz Federal Penitentiary as it stood about 1962, built from the Bureau of Prisons' plans and the Park Service's records. Widths, heights and cell sizes follow the real building; its length is about half, so it plays well with friends: half the cells per row, half of each wing.

## What is there
- **The cell room:** blocks A, B, C and D on three tiers (249 cells), Broadway, Michigan Avenue, Times Square, the library, both gun galleries.
- **The administration wing:** the main entrance, the sally port with all its barriers, the armory, the Control Center, the visitors' room, offices, the auditorium upstairs.
- **The dining wing:** the mess hall, the kitchen and bakery, the hospital above, the kitchen basement.
- **Below:** the shower room and the brick Citadel from the old army fort.
- **Outside:** the recreation yard, the roof, the lighthouse you can climb.

## What works
- The lever boxes at the ends of B and C block open a whole row of cell doors, or one chosen cell. A block's doors swing by hand; D block opens from its panels.
- The sally port is worked from the armory and the Control Center, barrier by barrier.
- A light switch in every cell and every room, row switches at the lever boxes.
- Taps, showers, toilets, the kitchen's machines, the elevator, bells, telephones, the siren, the tear gas in the mess hall.
- Press **E** on anything with a handle.

## Locks and keys (optional)
With [Keys & Locks](https://steamcommunity.com/sharedfiles/filedetails/?id=3849008577) and the [McPuppet Inventory System](https://steamcommunity.com/sharedfiles/filedetails/?id=3840357667) turned on, the doors and lever boxes need keys. The keys hang on boards in the **Armory** and the **Control Center** in the administration wing: room keys, master keys for each zone, and one that opens everything. Lockpicks work on most doors; the vaults are pick-proof. Without those mods every door simply opens.

## Multiplayer
Made for it: everyone sees the doors move and hears the gates.

## For game mode makers
The map has no game of its own. A game mode can drive it through the registry on the host:

```lua
SetString("alcatraz.cmd", "open B.1.e.s; close D.entrance; lights cell.B.1.e.s off; press arm.siren")
GetInt("alcatraz.open.D.entrance")   -- 1 while that door is open
```

## Community

Join the [Discord community](https://discord.gg/gNpRewdkxf) to post bug reports and suggestions.

## Install

Subscribe on the [Steam Workshop](https://steamcommunity.com/sharedfiles/filedetails/?id=3849008770), or clone this repository into
`Documents/Teardown/mods/alcatraz`. Play it from the **Mod manager** (Local files), or host it in multiplayer.

## Credits

Made by AgeOfAlgorithms and Claude (Anthropic). MIT licence.
