# Server interface reference

This document describes the HTTP interface currently registered by `Server-Vapor/ServerRoutes.swift` and `Server-Vapor/Tactical/TacticalRoutes.swift`. It is a code-derived reference, not an OpenAPI contract. Request and response bodies use JSON unless noted; routes returning `204` or `200` status have no JSON body where indicated.

## Conventions and shared data

- `:campaignId`, `:id`, `:userID`, `:membershipId`, `:owner`, `:name`, and `:token` are path parameters. UUID path values must be UUID strings.
- Browser clients authenticate with HTTP-only cookies: owner/admin routes use the owner session; player routes use the player session. Role checks vary by route and are called out below.
- `CharacterInput` fields: `id?`, `campaignName?`, `ownerName`, `name`, `tokenDescription?`, `referenceUrl?`, `statBlockId?`, `initiative?`, `initiativeGroupId?`, `initiativeGroupIndex?`, `stats?: [{key,current,max}]`, `currency?: [{unitId,amount}]`, `inventory?: [{id?,name,quantity,value,weight,url?,category?,containerId?,isContainer}]`, `revealStats?`, `autoSkipTurn?`, `useAppInitiativeRoll?`, `initiativeBonus?`, `isHidden?`, `revealOnTurn?`, `conditions?: [string]`.
- `PlayerView` is the character response projection: identity/owner/claim fields, name and token details, initiative/group, stats, currency, inventory, visibility and turn options, conditions, `isReferee`, and `isClaimable`.
- `InventoryListOperation` uses `{action:"upsert",itemId,entry:InventoryEntry}` or `{action:"remove",itemId}`. Upsert replaces or adds only that entry; remove is idempotent when the entry is already absent.
- `CampaignState`: `id,name,rulesetId,rulesetLabel,encounterState,claimTimeoutMinutes,isInviteOnly,userdataFiles,enabledRulesetIds,partyTreasure,currency,selectedMapID`.
- `GameState`: `round,encounterState,currentTurnId,currentTurnName,players: PlayerView[]`.
- For validation/auth failures, Vapor returns an HTTP error (often with a `reason` string); successful response types below describe the normal result.

## Character synchronization behavior

Character mutations update the server's in-memory copy and advance its revision and last-change time. A one-second server task broadcasts each changed character state once per revision to campaign listeners, coalescing bursts of edits. Character persistence is debounced: a dirty character is written after it has remained unchanged for five seconds. Failed writes remain dirty and are retried on later ticks; shutdown attempts a final flush. This persistence timing applies to character changes, while encounter/campaign metadata and deletions retain their own persistence behavior.

## Owner authentication and administration

| Method and path | Request | Response / access |
|---|---|---|
| `GET /auth/setup-availability` | none | `{available:boolean}`; reports whether the first owner can currently be created. |
| `POST /auth/signup` | `{email,password}` | `AuthSessionResponse {user:{id,email,isOwner}}`; sets owner cookie. First-owner setup only; production may require setup header. |
| `POST /auth/login` | `{email,password}` | Same session response and cookie. |
| `GET /auth/session` | none | `AuthSessionResponse`; owner cookie required. |
| `POST /auth/logout` | none | `200`; revokes current owner session and clears cookie. |
| `POST /admin/users` | `{email,password}` | `{id,email,isOwner}`; owner only, creates a non-owner account. |
| `POST /admin/owner/transfer` | `{email}` | `200`; transfers ownership to existing account and revokes current owner session. |
| `POST /admin/owner/email` | `{email}` | Updated `{id,email,isOwner}`. |
| `POST /admin/owner/password` | `{currentPassword,newPassword}` | `200`; revokes owner sessions. |
| `DELETE /admin/users/:userID` | none | `200`; deletes account, owner only. |
| `POST /admin/shutdown` | none | `200`; owner only, then stops server. |

## Player identity, membership, and live campaign state

| Method and path | Request | Response / access |
|---|---|---|
| `POST /player/join` | `{displayName,inviteToken?}` | `{player:{id,campaignID,loginName,displayName,isReferee},campaign:CampaignState}`; sets player cookie. `inviteToken` is accepted in the DTO, though this route's handler does not consume it. |
| `GET /player/session` | none | Player identity plus active campaign; refreshes claim activity. |
| `PATCH /player/session` | `{displayName,inviteToken?}` | Player identity plus campaign; renames player and refreshes cookie. |
| `POST /player/logout` | none | `200`; revokes the player session, releases the player's active campaign character claims, and clears the player cookie. |
| `PATCH /me` | `{displayName,inviteToken?}` | `{id,campaignID,loginName,displayName,isReferee}`. |
| `GET /me` | none | Same player identity projection. |
| `GET /me/campaigns` | none | `CampaignSummary[]` for memberships. |
| `POST /campaigns/:campaignId/keepalive` | none | `200`; active campaign member, refreshes claim activity. |
| `GET /campaigns/:campaignId/events` | none; request `Accept: text/event-stream` for streaming | SSE: `snapshot`, then campaign events. Snapshot data is `{campaign:CampaignState,gameState:GameState}`. The `turn-changed` event uses the compact `{round,currentTurnId,revealedCharacter?}` payload. Without event-stream Accept, returns one snapshot event as text. |
| `GET /campaign/events` | none; `Accept: text/event-stream` for streaming | SSE snapshot/events for active campaign selection: `{campaign:CampaignState|null}`. |
| `GET /campaigns/:campaignId/members` | none | `CampaignMemberSummary[]`; owner/referee invite manager. |
| `POST /campaigns/:campaignId/invites` | `{playerName?}` | `{campaign:CampaignSummary,token,playerName?}`; invite manager. |
| `POST /campaigns/:campaignId/members` | `{playerName}` | `CampaignMemberSummary`; invite manager. |
| `DELETE /campaigns/:campaignId/members/:membershipId` | none | `204`; invite manager; releases that member's character claims. |
| `POST /invites/:token/accept` | none | `CampaignSummary`; player session required. |

## Campaign, encounter, and characters

| Method and path | Request | Response / access |
|---|---|---|
| `GET /campaign` | none | Active `CampaignState`. |
| `POST /campaign` | `{name,rulesetId,claimTimeoutMinutes?,isInviteOnly?,refereeSessionIds?}` | `CampaignState`; updates/creates the legacy active campaign and configures active store. |
| `POST /campaigns` | Same campaign input | `CampaignSummary`; creates a campaign. |
| `GET /campaigns` | none | `CampaignSummary[]`. |
| `PATCH /campaigns/:campaignId` | Same campaign input | `CampaignSummary`; updates campaign metadata; optional referee session IDs are also applied. |
| `POST /campaigns/:campaignId/select` | none | Selected `CampaignState`; owner only. |
| `GET /state` | optional `view=referee` | `GameState`; referee view requires referee access; ordinary view filters hidden state. |
| `POST /turn-complete` | `{expectedRound,expectedCurrentTurnId}` | `{round,currentTurnId,revealedCharacter?}`; advances turn only when the expected turn still matches; `409` if another client already changed it. |
| `POST /turn-set/:id` | none | `{round,currentTurnId,revealedCharacter?}`; referee sets current turn by character UUID. |
| `POST /encounter/new` | none | Updated `GameState`; resets encounter. |
| `POST /encounter/start` | none | Updated `GameState`; enters initiative rolling and auto-rolls unset referee characters with app rolls enabled. Automatically activates if every participating character already has initiative. |
| `POST /encounter/activate` | none | Updated `GameState`; referee force-starts round one, auto-rolling unset characters with app rolls enabled and leaving manual-only characters unrolled. |
| `POST /encounter/resume` | none | Updated `GameState`; resumes encounter. |
| `POST /encounter/suspend` | none | Updated `GameState`; suspends encounter. |
| `GET /players/:owner/characters` | none | `PlayerView[]` for owner UUID in the active campaign. |
| `POST /players/:owner/rename` | `{name}` | `200`; renames the owner's characters. |
| `GET /campaigns/:campaignId/me/characters` | none | `PlayerView[]` belonging to current player session. |
| `GET /campaigns/:campaignId/characters` | none | All campaign `PlayerView[]`; referee only. |
| `POST /campaigns/:campaignId/me/characters` | `CharacterInput` | Created/updated `PlayerView`; creates a character or updates by supplied ID. |
| `PATCH /campaigns/:campaignId/me/characters/:id` | `CharacterInput` | Updated `PlayerView`; character must be owned by current session. |
| `PATCH /campaigns/:campaignId/me/characters/:id/inventory` | `{operations:[{action:"upsert",itemId,entry}|{action:"remove",itemId}]}` | Updated `PlayerView`; applies only changed inventory entries for a character owned by the current player. |
| `POST /campaigns/:campaignId/me/characters/:id/claim` | none | Claimed `PlayerView`. |
| `POST /campaigns/:campaignId/me/characters/:id/release` | none | Released `PlayerView`. |
| `DELETE /campaigns/:campaignId/me/characters/:id` | none | `200`; deletes owned character. |
| `POST /referee/campaigns/:campaignId/characters/:id/claim` | none | Claimed `PlayerView`; referee. |
| `POST /referee/campaigns/:campaignId/characters/:id/release` | none | Released `PlayerView`; referee. |
| `POST /referee/campaigns/:campaignId/characters/:id/release-to-pool` | none | Claimable `PlayerView`; referee. |
| `PATCH /referee/campaigns/:campaignId/characters/:id/inventory` | `{operations:[InventoryListOperation]}` | Updated `PlayerView`; referee applies item-level inventory mutations. |
| `PATCH /characters/:id/visibility` | `{isHidden?,revealOnTurn?}` | Updated `PlayerView`; referee. |
| `PATCH /characters/stat-adjustment` | `{characterId,statId,adjustment}` | `204`; active campaign member may adjust a controlled character, referee may adjust any campaign character. Applies the signed delta to the current server-side stat value and broadcasts state. |
| `PATCH /characters/:id/initiative` | `{initiative:number|null}` | Updated `PlayerView`; active campaign member may update a controlled character, referee may update any campaign character. `null` clears initiative. Broadcasts state. |
| `PATCH /characters/:id/conditions` | `{conditions:string[]}` | Updated `PlayerView`; active campaign member may update a controlled character, referee may update any campaign character. Replaces only that character's conditions and broadcasts state. |
| `PATCH /characters/:id/rename` | `{name}` | `200`; referee. |
| `DELETE /characters/:id` | none | `200`; referee. |
| `POST /conditions` | `{name,conditions:[string]}` | `200`; referee sets conditions for the named character(s). |
| `GET /user/:name` | none | `{name,initiative?}`. |
| `GET /users` | none | `[{name,initiative?}]`. |
| `DELETE /users` | none | `200`; referee clears active campaign users/characters. |

## Treasure, rules, and libraries

| Method and path | Request | Response / access |
|---|---|---|
| `PUT /campaign/party-treasure` | `{items:InventoryEntry[],currency?:CurrencyAmount[]}` | Updated `CampaignState`; active participant. Replaces shared treasure list; currency is optional. |
| `PATCH /campaign/party-treasure` | `{operations:[{action:"upsert",itemId,entry}|{action:"remove",itemId}],currency?:CurrencyAmount[]}` | Updated `CampaignState`; applies item-level changes to shared treasure. Optional currency replaces party currency. |
| `POST /campaign/party-treasure/claim` | `{characterId,itemId,quantity?}` | Updated `CampaignState`; adds requested stock to character inventory and removes it from party treasure in one database transaction. Concurrent claims are serialized and insufficient remaining stock returns `409`. |
| `POST /campaign/party-treasure/deposit` | `{characterId,itemId,quantity}` | Updated `CampaignState`; removes requested stock from an owned or claimed character (or any character for a referee) and adds it to party treasure in one database transaction. Concurrent party treasure mutations are serialized; insufficient inventory returns `409`. |
| `GET /conditions-library` | none | Active `RuleSetLibrary`. |
| `GET /rulesets` | none | `RulesetSummary[]`. |
| `GET /creature-library?rulesetId=&query=&limit=` | none; limit defaults to 50 | `CreatureLibraryResponse {rulesetId,rulesetLabel,query,totalMatches,hasMore,creatures}`. Ruleset must be enabled. |
| `GET /equipment-library?rulesetId=&query=&limit=` | none; limit defaults to 100 | `EquipmentLibraryResponse {rulesetId,rulesetLabel,query,totalMatches,hasMore,items}`. Ruleset must be enabled. |
| `POST /creature-library/import` | `{files:[{filename,contents}],overwrite?}` | `{rulesetId,destination,imported,skipped}`; referee. |
| `GET /campaign/userdata` | none | `{rulesetId,enabledRulesetIds,rulesets,files:[{name,rulesetId,kind,selected,missing}]}`. |
| `PUT /campaign/userdata` | `{files:[string]}` | Updated `CampaignState`; referee. |
| `PUT /campaign/userdata/rulesets` | `{enabledRulesetIds:[string]}` | Updated `CampaignState`; referee. |
| `POST /campaign/libraries/import` | `{rulesetId,files:[{filename,contents}],overwrite?}` | `CampaignUserDataResponse`; referee. |
| `POST /campaign/userdata/open-folders` | none | `200`; opens local ruleset/userdata folders when supported. |

## Server utility routes

| Method and path | Request | Response |
|---|---|---|
| `GET /health` | none | Plain text `ok`. |
| `GET /server-ip` | none | `{ip,localIP,publicIP?}`. |
| `GET /` | none | Redirect to admin page on localhost, otherwise player page. |

## Tactical routes (`/tactical`)

| Method and path | Request | Response / access |
|---|---|---|
| `GET /tactical/health` | none | Plain text `ok`. |
| `GET /tactical/map` | none | `TacticalMapState`; participant. Player view masks secret doors. |
| `GET /tactical/maps` | none | `TacticalMapSummary[] {id,name,selected}`. |
| `PUT /tactical/map` | `{mapID}` | Selected `TacticalMapSummary`; referee, encounter must be new. |
| `POST /tactical/maps/import` | `{filename,imageBase64,map:TacticalMapState}` | Selected `TacticalMapSummary`; referee; PNG max 20 MiB. |
| `POST /tactical/maps/import-archive` | `{filename,archiveBase64}` | Selected `TacticalMapSummary`; referee; archive max 35 MiB. |
| `GET /tactical/map/image` | none | PNG bytes for selected map. |
| `GET /tactical/player-placement` | none | `{bounds:{west,east,south,north}|null,isOverride}`. |
| `PUT /tactical/player-placement` | `{bounds:{west,east,south,north}|null,useMapDefault?}` | Same placement response; referee, encounter must be new. |
| `GET /tactical/tokens` | none | `TacticalTokenSnapshot[]`; hidden tokens omitted for players. |
| `GET /tactical/characters` | none | `PlayerView[]`; all for referee, controlled characters for player. |
| `POST /tactical/tokens/place` | `{characterId,x,y}` | `TacticalTokenSnapshot`; participant may place a controlled character. |
| `GET /tactical/events` | `Accept: text/event-stream` | SSE `token-updated` with `{token:TacticalTokenSnapshot}`. |

`TacticalMapState` is a structured map document: format/version/image path, grid dimensions and coordinate convention, blocked tiles, terrain/elevation, edges, presentation, player placement, and stickers. Its detailed field definitions live in `Server-Vapor/Tactical/TacticalModels.swift` and `Docs/TTTM_FORMAT.md`.

## Payload size and operation granularity

These are the strongest current over-payload or coarse-update cases:

1. **General character edits still use a `CharacterInput`.** Creation and detail saves still send stats, currency, visibility, and settings together. Health/stat adjustment buttons use `PATCH /characters/stat-adjustment`; initiative and condition edits use focused PATCH routes; inventory editors use the player/referee inventory routes with per-entry operations. General detail saves omit inventory, initiative, and conditions, so these focused fields are not overwritten by stale detail forms. Stats, currency, visibility, and settings can still be overwritten by concurrent broad detail saves.

2. **Party treasure still has a broad compatibility route.** `PUT /campaign/party-treasure` replaces the complete list. The web client now uses `PATCH /campaign/party-treasure` with item-level upsert/remove operations for edits. Claims and deposits serialize against those mutations and persist both sides of each transfer in one database transaction. A currency-only endpoint and revision preconditions could further narrow or protect edits.

3. **Campaign metadata update requires `name` and `rulesetId` even for a settings change.** `PATCH /campaigns/:campaignId` also changes claim timeout, invite-only setting, and referee IDs. Since the ruleset is immutable after creation, requiring and resending it is redundant; independently changing one setting should not need a stale full metadata form. Use optional patch fields with clear omission semantics.

4. **`POST /campaign` and `POST /campaigns` share a broad campaign input.** Creation needs name/ruleset and initial options; the legacy active-campaign update also uses the same type, defaulting omitted `isInviteOnly` to false. The shared DTO encourages clients to send fields irrelevant to their operation and can reset an option on an incomplete update. Separate create/update request types.

5. **Campaign responses are large for narrow mutations.** Treasure claim returns all of `CampaignState`, including the full party treasure/currency and userdata/ruleset settings. The client needs updated treasure, and other clients use SSE, so returning the changed item plus a revision (or a compact treasure view) would reduce response size. Similar full `GameState` responses from turn actions are useful to immediately redraw the board, so they are less clearly overkill.

6. **Map import duplicates binary data into JSON as base64.** `POST /tactical/maps/import` sends a PNG plus map metadata in one JSON body; base64 expands the binary payload and temporarily duplicates it in memory. Multipart upload would be more efficient for large maps. Archive import also base64-encodes the archive, though the route caps it at 35 MiB.

7. **Some accepted fields are ignored by handlers.** `ownerName` and `campaignName` are present in `CharacterInput`, but the campaign character handlers use the authenticated session and active campaign instead. `inviteToken` is accepted by `PlayerJoinInput`, but `/player/join`, `/player/session`, and `/me` do not read it. These fields add payload and make the contract look more capable than the handlers; remove them from these requests or implement their intended behavior.

## Notes for API evolution

`CharacterInput` has many optional fields, but the current `upsertCharacter` operation applies every non-`nil` field and treats several fields such as name/initiative as values to set. Therefore omission is not a general JSON Merge Patch contract, and `null` versus omitted behavior should not be assumed without checking the handler. Any new narrow mutation should state whether it is an increment, replacement, or conditional update and should carry a version/revision when multiple clients can edit the same state.
