package com.playertracker.android.ui

import android.app.Application
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.datastore.preferences.core.edit
import androidx.datastore.preferences.core.stringPreferencesKey
import androidx.datastore.preferences.preferencesDataStore
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.jakewharton.retrofit2.converter.kotlinx.serialization.asConverterFactory
import com.playertracker.android.api.ApiService
import com.playertracker.android.models.*
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.json.Json
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.logging.HttpLoggingInterceptor
import retrofit2.Retrofit
import retrofit2.Response
import java.util.*

private val android.content.Context.dataStore by preferencesDataStore(name = "settings")
private const val DEFAULT_SERVER_URL = "http://10.0.2.2:8080"

class PlayerAppViewModel(application: Application) : AndroidViewModel(application) {
    private val context = application.applicationContext
    private val json = Json { ignoreUnknownKeys = true }

    var serverURLString by mutableStateOf(DEFAULT_SERVER_URL)
    var playerName by mutableStateOf("")
    var ownerId by mutableStateOf(UUID.randomUUID())
    var playerSession by mutableStateOf<PlayerSessionDTO?>(null)

    var campaign by mutableStateOf<CampaignStateDTO?>(null)
    var ruleSet by mutableStateOf<RuleSetLibraryDTO?>(null)
    var gameState by mutableStateOf<GameStateDTO?>(null)
    var myCharacters by mutableStateOf<List<PlayerViewDTO>>(emptyList())
    var statusMessage by mutableStateOf("Not connected")
    var isLoading by mutableStateOf(false)
    var lastError by mutableStateOf<String?>(null)

    private var refreshJob: Job? = null
    private val refreshMutex = Mutex()

    private val serverURLKey = stringPreferencesKey("android.serverURL")
    private val playerNameKey = stringPreferencesKey("android.playerName")
    private val ownerIdKey = stringPreferencesKey("android.ownerId")
    private val playerSessionTokenKey = stringPreferencesKey("android.playerSessionToken")
    private var playerSessionToken: String? = null

    init {
        viewModelScope.launch {
            val prefs = context.dataStore.data.first()
            serverURLString = prefs[serverURLKey] ?: DEFAULT_SERVER_URL
            playerName = prefs[playerNameKey] ?: ""
            val rawId = prefs[ownerIdKey]
            if (rawId != null) {
                ownerId = UUID.fromString(rawId)
            } else {
                val fresh = UUID.randomUUID()
                ownerId = fresh
                context.dataStore.edit { it[ownerIdKey] = fresh.toString() }
            }
            playerSessionToken = prefs[playerSessionTokenKey]
            connect()
        }
    }

    fun startPolling() {
        refreshJob?.cancel()
        refreshJob = viewModelScope.launch {
            while (isActive) {
                refreshAll(showStatus = false)
                delay(5000)
            }
        }
    }

    fun stopPolling() {
        refreshJob?.cancel()
        refreshJob = null
    }

    fun connect() {
        viewModelScope.launch {
            saveSettings()
            refreshAll(showStatus = true)
            startPolling()
        }
    }

    fun applySettings(serverURL: String, playerName: String, onComplete: () -> Unit) {
        viewModelScope.launch {
            val trimmedURL = serverURL.trim()
            val trimmedName = playerName.trim()
            if (trimmedURL.isEmpty()) {
                statusMessage = "Enter a valid server URL."
                onComplete()
                return@launch
            }

            serverURLString = trimmedURL
            this@PlayerAppViewModel.playerName = trimmedName
            saveSettings()
            refreshAll(showStatus = true)
            startPolling()

            if (trimmedName.isNotEmpty()) {
                savePlayerName()
            }

            onComplete()
        }
    }

    private suspend fun saveSettings() {
        context.dataStore.edit {
            it[serverURLKey] = serverURLString
            it[playerNameKey] = playerName
        }
    }

    private fun getApiService(): ApiService? {
        return try {
            val normalized = if (serverURLString.startsWith("http://") || serverURLString.startsWith("https://")) {
                serverURLString
            } else {
                "http://$serverURLString"
            }
            val baseUrl = if (normalized.endsWith("/")) normalized else "$normalized/"
            
            val logging = HttpLoggingInterceptor().apply {
                level = HttpLoggingInterceptor.Level.BODY
                redactHeader("Cookie")
                redactHeader("Set-Cookie")
            }
            val client = OkHttpClient.Builder()
                .addInterceptor { chain ->
                    val request = chain.request().newBuilder().apply {
                        playerSessionToken?.takeIf { it.isNotBlank() }?.let {
                            addHeader("Cookie", "roll4_player_session=$it")
                        }
                    }.build()
                    chain.proceed(request)
                }
                .addInterceptor(logging)
                .build()

            Retrofit.Builder()
                .baseUrl(baseUrl)
                .client(client)
                .addConverterFactory(json.asConverterFactory("application/json".toMediaType()))
                .build()
                .create(ApiService::class.java)
        } catch (e: Exception) {
            null
        }
    }

    suspend fun refreshAll(showStatus: Boolean) {
        refreshMutex.withLock {
            val api = getApiService() ?: return
            if (playerSessionToken.isNullOrBlank()) {
                playerSession = null
                campaign = null
                gameState = null
                myCharacters = emptyList()
                if (showStatus) statusMessage = "Join the campaign to continue."
                return
            }
            isLoading = true
            try {
                val resolvedSession = api.fetchPlayerSession()
                val resolvedCampaign = resolvedSession.campaign
                val resolvedRuleSet = api.fetchConditionLibrary()
                val resolvedState = api.fetchState()
                val characters = api.fetchMyCharacters(resolvedCampaign.id.toString())

                playerSession = resolvedSession
                ownerId = resolvedSession.player.id
                playerName = resolvedSession.player.displayName
                campaign = resolvedCampaign
                ruleSet = resolvedRuleSet
                gameState = resolvedState
                myCharacters = characters
                lastError = null
                if (showStatus) statusMessage = "Connected"
            } catch (e: Exception) {
                if (e is retrofit2.HttpException && (e.code() == 401 || e.code() == 403)) {
                    playerSessionToken = null
                    playerSession = null
                    context.dataStore.edit { it.remove(playerSessionTokenKey) }
                }
                lastError = e.localizedMessage
                if (showStatus || campaign == null) statusMessage = e.localizedMessage ?: "Unknown error"
            } finally {
                isLoading = false
            }
        }
    }

    fun savePlayerName() {
        viewModelScope.launch {
            val api = getApiService() ?: return@launch
            val trimmedName = playerName.trim()
            if (trimmedName.isEmpty()) {
                statusMessage = "Enter a player name."
                return@launch
            }
            try {
                playerName = trimmedName
                val response = if (playerSessionToken.isNullOrBlank()) {
                    api.joinPlayerSession(PlayerJoinInputDTO(trimmedName))
                } else {
                    api.renamePlayerSession(PlayerJoinInputDTO(trimmedName))
                }
                if (!response.isSuccessful) throw retrofit2.HttpException(response)
                val token = response.headers()["Set-Cookie"]
                    ?.split(';')?.firstOrNull()?.substringAfter("roll4_player_session=", "")
                    ?.takeIf { it.isNotBlank() }
                if (token != null) {
                    playerSessionToken = token
                    context.dataStore.edit { it[playerSessionTokenKey] = token }
                }
                playerSession = response.body()
                saveSettings()
                statusMessage = "Joined as $trimmedName."
                refreshAll(showStatus = false)
            } catch (e: Exception) {
                statusMessage = e.localizedMessage ?: "Error saving player name"
            }
        }
    }

    fun saveCharacter(draft: CharacterDraft) {
        viewModelScope.launch {
            val api = getApiService() ?: return@launch
            val currentCampaign = campaign ?: return@launch
            val trimmedOwnerName = playerName.trim()
            val trimmedCharacterName = draft.name.trim()
            val trimmedInitiativeBonus = draft.initiativeBonus.trim()

            if (trimmedOwnerName.isEmpty()) {
                statusMessage = "Save a player name before creating characters."
                return@launch
            }
            if (trimmedCharacterName.isEmpty()) {
                statusMessage = "Character name is required."
                return@launch
            }

            val initiativeBonus = if (trimmedInitiativeBonus.isEmpty()) {
                0
            } else {
                trimmedInitiativeBonus.toIntOrNull()
            }
            if (initiativeBonus == null) {
                statusMessage = "Initiative bonus must be a valid number."
                return@launch
            }
            
            try {
                val payload = CharacterInputDTO(
                    id = draft.id,
                    campaignName = currentCampaign.name,
                    ownerId = ownerId,
                    ownerName = trimmedOwnerName,
                    name = trimmedCharacterName,
                    initiative = draft.id?.let { id -> myCharacters.find { it.id == id }?.initiative },
                    stats = draft.buildStatsPayload(ruleSet?.allowNegativeHealth ?: false),
                    revealStats = draft.revealStats,
                    autoSkipTurn = draft.autoSkipTurn,
                    useAppInitiativeRoll = draft.useAppInitiativeRoll,
                    initiativeBonus = initiativeBonus,
                    conditions = draft.selectedConditions.toList().sorted()
                )
                api.createCharacter(currentCampaign.id.toString(), payload)
                statusMessage = if (draft.id == null) "Character added." else "Character saved."
                refreshAll(showStatus = false)
            } catch (e: Exception) {
                statusMessage = e.localizedMessage ?: "Error saving character"
            }
        }
    }

    fun deleteCharacter(id: UUID) {
        viewModelScope.launch {
            val api = getApiService() ?: return@launch
            try {
                val currentCampaign = campaign ?: return@launch
                api.deleteMyCharacter(currentCampaign.id.toString(), id.toString())
                statusMessage = "Character deleted."
                refreshAll(showStatus = false)
            } catch (e: Exception) {
                statusMessage = e.localizedMessage ?: "Error deleting character"
            }
        }
    }

    fun completeTurn() {
        viewModelScope.launch {
            val api = getApiService() ?: return@launch
            try {
                val state = gameState ?: run {
                    refreshAll(showStatus = false)
                    return@launch
                }
                val currentTurnId = state.currentTurnId ?: run {
                    refreshAll(showStatus = false)
                    return@launch
                }
                api.completeTurn(TurnCompleteInputDTO(state.round, currentTurnId))
                statusMessage = "Turn advanced."
                refreshAll(showStatus = false)
            } catch (e: Exception) {
                if (e is retrofit2.HttpException && e.code() == 409) {
                    statusMessage = "The turn changed on another device. State refreshed."
                    refreshAll(showStatus = false)
                    return@launch
                }
                statusMessage = e.localizedMessage ?: "Error completing turn"
            }
        }
    }

    fun adjustStat(character: PlayerViewDTO, statKey: String, delta: Int) {
        viewModelScope.launch {
            val api = getApiService() ?: return@launch
            try {
                api.adjustStat(StatAdjustmentInputDTO(character.id, statKey, delta))
                refreshAll(showStatus = false)
            } catch (e: Exception) { statusMessage = e.localizedMessage ?: "Error adjusting stat" }
        }
    }

    fun setInitiative(character: PlayerViewDTO, initiative: Double?) {
        viewModelScope.launch {
            val api = getApiService() ?: return@launch
            try {
                api.updateInitiative(character.id.toString(), CharacterInitiativeInputDTO(initiative))
                statusMessage = if (initiative == null) "Initiative cleared." else "Initiative set."
                refreshAll(showStatus = false)
            } catch (e: Exception) {
                statusMessage = e.localizedMessage ?: "Error setting initiative"
            }
        }
    }

    fun updateConditions(character: PlayerViewDTO, conditions: List<String>) {
        viewModelScope.launch {
            val api = getApiService() ?: return@launch
            try {
                api.updateConditions(character.id.toString(), CharacterConditionsInputDTO(conditions))
                refreshAll(showStatus = false)
            } catch (e: Exception) {
                lastError = "Failed to update conditions: ${e.message}"
            }
        }
    }

    fun clearInitiative(character: PlayerViewDTO) {
        setInitiative(character, null)
    }

    val isMyTurn: Boolean
        get() = myCharacters.any { it.id == gameState?.currentTurnId }

    fun isCurrentTurn(character: PlayerViewDTO) = gameState?.currentTurnId == character.id

    fun claimCharacter(character: PlayerViewDTO) {
        val currentCampaign = campaign ?: return
        viewModelScope.launch {
            try { getApiService()?.claimCharacter(currentCampaign.id.toString(), character.id.toString()); refreshAll(false) }
            catch (e: Exception) { statusMessage = e.localizedMessage ?: "Could not claim character" }
        }
    }

    fun releaseCharacter(character: PlayerViewDTO) {
        val currentCampaign = campaign ?: return
        viewModelScope.launch {
            try { getApiService()?.releaseCharacter(currentCampaign.id.toString(), character.id.toString()); refreshAll(false) }
            catch (e: Exception) { statusMessage = e.localizedMessage ?: "Could not release character" }
        }
    }

    fun saveInventory(character: PlayerViewDTO, items: List<InventoryEntryDTO>) {
        val currentCampaign = campaign ?: return
        viewModelScope.launch {
            try {
                val ops = inventoryDiff(character.inventory.orEmpty(), items)
                if (ops.isNotEmpty()) getApiService()?.updateInventory(currentCampaign.id.toString(), character.id.toString(), InventoryListUpdateInputDTO(ops))
                refreshAll(false)
            } catch (e: Exception) { statusMessage = e.localizedMessage ?: "Could not save inventory" }
        }
    }

    fun saveCharacterCurrency(character: PlayerViewDTO, currency: List<CurrencyAmountDTO>) {
        val currentCampaign = campaign ?: return
        viewModelScope.launch {
            try {
                getApiService()?.createCharacter(
                    currentCampaign.id.toString(),
                    CharacterInputDTO(
                        id = character.id,
                        campaignName = currentCampaign.name,
                        ownerId = ownerId,
                        ownerName = playerSession?.player?.displayName ?: playerName,
                        name = character.name,
                        currency = currency
                    )
                )
                refreshAll(false)
            } catch (e: Exception) { statusMessage = e.localizedMessage ?: "Could not save character currency" }
        }
    }

    fun sendInventoryToTreasure(character: PlayerViewDTO, item: InventoryEntryDTO, quantity: Int) {
        val itemId = item.id ?: return
        viewModelScope.launch {
            try {
                campaign = getApiService()?.depositInventoryItem(PartyTreasureDepositInputDTO(character.id, itemId, quantity))
                refreshAll(false)
                statusMessage = "Sent $quantity ${item.name} to party treasure."
            } catch (e: Exception) { statusMessage = e.localizedMessage ?: "Could not deposit item" }
        }
    }

    fun claimTreasure(character: PlayerViewDTO, item: InventoryEntryDTO, quantity: Int) {
        val itemId = item.id ?: return
        viewModelScope.launch {
            try {
                campaign = getApiService()?.claimPartyTreasure(PartyTreasureClaimInputDTO(character.id, itemId, quantity))
                refreshAll(false)
            } catch (e: Exception) { statusMessage = e.localizedMessage ?: "Could not claim item" }
        }
    }

    fun savePartyTreasure(items: List<InventoryEntryDTO>, currency: List<CurrencyAmountDTO>) {
        val currentCampaign = campaign ?: return
        viewModelScope.launch {
            try {
                val operations = inventoryDiff(currentCampaign.partyTreasure.orEmpty(), items)
                campaign = getApiService()?.updatePartyTreasure(InventoryListUpdateInputDTO(operations, currency))
                refreshAll(false)
            } catch (e: Exception) { statusMessage = e.localizedMessage ?: "Could not save party treasure" }
        }
    }

    fun signOut() {
        viewModelScope.launch {
            try { getApiService()?.logoutPlayerSession() } catch (_: Exception) { }
            playerSessionToken = null
            playerSession = null
            context.dataStore.edit { it.remove(playerSessionTokenKey) }
            refreshAll(showStatus = true)
        }
    }

    fun rollInitiativeForMyCharacters() {
        viewModelScope.launch {
            val candidates = myCharacters.filter { it.initiative == null && it.useAppInitiativeRoll }
            for (character in candidates) {
                val roll = DiceLogic.roll(ruleSet?.standardDie ?: "1d20") ?: continue
                try { getApiService()?.updateInitiative(character.id.toString(), CharacterInitiativeInputDTO((roll + character.initiativeBonus).toDouble())) }
                catch (e: Exception) { statusMessage = e.localizedMessage ?: "Could not roll initiative"; break }
            }
            refreshAll(false)
        }
    }

    fun refereeEncounterAction(action: String) {
        if (playerSession?.player?.isReferee != true) return
        viewModelScope.launch {
            try {
                val api = getApiService() ?: return@launch
                gameState = when (action) {
                    "new" -> api.newEncounter()
                    "start" -> api.startInitiative()
                    "activate" -> api.forceActivateEncounter()
                    "suspend" -> api.suspendEncounter()
                    else -> api.resumeEncounter()
                }
                refreshAll(false)
            } catch (e: Exception) { statusMessage = e.localizedMessage ?: "Encounter update failed" }
        }
    }

    fun setCurrentTurn(character: PlayerViewDTO) {
        if (playerSession?.player?.isReferee != true) return
        viewModelScope.launch {
            try { getApiService()?.setCurrentTurn(character.id.toString()); refreshAll(false) }
            catch (e: Exception) { statusMessage = e.localizedMessage ?: "Could not select turn" }
        }
    }

    private fun inventoryDiff(old: List<InventoryEntryDTO>, new: List<InventoryEntryDTO>): List<InventoryListOperationDTO> {
        val before = old.mapNotNull { it.id?.let { id -> id to it } }.toMap()
        val after = new.mapNotNull { it.id?.let { id -> id to it } }.toMap()
        return buildList {
            before.keys.filterNot(after::containsKey).forEach { add(InventoryListOperationDTO("remove", it)) }
            after.forEach { (id, entry) -> if (before[id] != entry) add(InventoryListOperationDTO("upsert", id, entry)) }
        }
    }
}
