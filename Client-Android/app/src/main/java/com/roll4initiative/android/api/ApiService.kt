package com.playertracker.android.api

import com.playertracker.android.models.*
import retrofit2.http.*
import retrofit2.Response
import java.util.UUID

interface ApiService {
    @POST("player/join")
    suspend fun joinPlayerSession(@Body input: PlayerJoinInputDTO): Response<PlayerSessionDTO>

    @GET("player/session")
    suspend fun fetchPlayerSession(): PlayerSessionDTO

    @PATCH("player/session")
    suspend fun renamePlayerSession(@Body input: PlayerJoinInputDTO): Response<PlayerSessionDTO>

    @POST("player/logout")
    suspend fun logoutPlayerSession(): Response<Unit>

    @GET("campaign")
    suspend fun fetchCampaign(): CampaignStateDTO

    @GET("conditions-library")
    suspend fun fetchConditionLibrary(): RuleSetLibraryDTO

    @GET("state")
    suspend fun fetchState(): GameStateDTO

    @GET("players/{ownerId}/characters")
    suspend fun fetchCharacters(
        @Path("ownerId") ownerId: String,
        @Query("campaign") campaignName: String?
    ): List<PlayerViewDTO>

    @POST("players/{ownerId}/rename")
    suspend fun renameOwner(
        @Path("ownerId") ownerId: String,
        @Body payload: CharacterRenameInputDTO
    )

    @POST("characters")
    suspend fun upsertCharacter(@Body input: CharacterInputDTO): PlayerViewDTO

    @DELETE("characters/{id}")
    suspend fun deleteCharacter(@Path("id") id: String)

    @POST("turn-complete")
    suspend fun completeTurn(@Body input: TurnCompleteInputDTO): TurnStateUpdateDTO

    @POST("turn-set/{id}")
    suspend fun setCurrentTurn(@Path("id") id: String): TurnStateUpdateDTO

    @GET("campaigns/{campaignId}/me/characters")
    suspend fun fetchMyCharacters(@Path("campaignId") campaignId: String): List<PlayerViewDTO>

    @POST("campaigns/{campaignId}/me/characters")
    suspend fun createCharacter(@Path("campaignId") campaignId: String, @Body input: CharacterInputDTO): PlayerViewDTO

    @PATCH("characters/{id}/initiative")
    suspend fun updateInitiative(@Path("id") id: String, @Body input: CharacterInitiativeInputDTO): PlayerViewDTO

    @PATCH("characters/{id}/conditions")
    suspend fun updateConditions(@Path("id") id: String, @Body input: CharacterConditionsInputDTO): PlayerViewDTO

    @PATCH("characters/stat-adjustment")
    suspend fun adjustStat(@Body input: StatAdjustmentInputDTO): Response<Unit>

    @POST("campaigns/{campaignId}/me/characters/{id}/claim")
    suspend fun claimCharacter(@Path("campaignId") campaignId: String, @Path("id") id: String): PlayerViewDTO

    @POST("campaigns/{campaignId}/me/characters/{id}/release")
    suspend fun releaseCharacter(@Path("campaignId") campaignId: String, @Path("id") id: String): PlayerViewDTO

    @DELETE("campaigns/{campaignId}/me/characters/{id}")
    suspend fun deleteMyCharacter(@Path("campaignId") campaignId: String, @Path("id") id: String): Response<Unit>

    @PATCH("campaigns/{campaignId}/me/characters/{id}/inventory")
    suspend fun updateInventory(
        @Path("campaignId") campaignId: String,
        @Path("id") id: String,
        @Body input: InventoryListUpdateInputDTO
    ): PlayerViewDTO

    @PATCH("campaign/party-treasure")
    suspend fun updatePartyTreasure(@Body input: InventoryListUpdateInputDTO): CampaignStateDTO

    @POST("campaign/party-treasure/claim")
    suspend fun claimPartyTreasure(@Body input: PartyTreasureClaimInputDTO): CampaignStateDTO

    @POST("campaign/party-treasure/deposit")
    suspend fun depositInventoryItem(@Body input: PartyTreasureDepositInputDTO): CampaignStateDTO

    @POST("encounter/new") suspend fun newEncounter(): GameStateDTO
    @POST("encounter/start") suspend fun startInitiative(): GameStateDTO
    @POST("encounter/activate") suspend fun forceActivateEncounter(): GameStateDTO
    @POST("encounter/suspend") suspend fun suspendEncounter(): GameStateDTO
    @POST("encounter/resume") suspend fun resumeEncounter(): GameStateDTO
}
