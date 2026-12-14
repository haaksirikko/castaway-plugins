#pragma semicolon true
#pragma newdecls required

#include <sourcemod>
#include <sdkhooks>
#include <sdktools>
#include <dhooks>
#include <tf2>
#include <tf2_stocks>

#define PLUGIN_NAME "Old Taunt Mechanics"
#define PLUGIN_FILE_NAME "old-taunt-mechanics"

public Plugin myinfo =
{
	name = PLUGIN_NAME,
	author = "huutti",
	description = "Reverts taunt mechanics (taunt sliding)",
	version = "1.0.0",
	url = ""
};

#define TAUNT_BASE_WEAPON 0

ConVar cvar_enable;
ConVar cvar_cancel_move;
ConVar cvar_slide_time;
ConVar cvar_slide_special;
ConVar cvar_no_delay;

DynamicDetour detour_CTFPlayer_CanMoveDuringTaunt;
DynamicDetour detour_CTFPlayer_TFPlayerThink;
DynamicDetour detour_CTFPlayer_StopTaunt;

// CTFPlayer::StopTaunt(bForceRemoveProp)
Handle sdkcall_CTFPlayer_StopTaunt;

int offset_CTFPlayer_m_flTauntStartTime;
int offset_CTFPlayer_m_flTauntNextStartTime;
int offset_CTFPlayer_m_flTauntRemoveTime;
int delta_CTFPlayer_m_iSpawnCounterMinusTauntNextStartTime;
int delta_CTFPlayer_m_iSpawnCounterMinusTauntRemoveTime;
int delta_CTFPlayer_m_iSpawnCounterMinusVehicleReverseTime;
int offset_CTFPlayer_m_bIsTeleportingUsingEurekaEffect;

// Only used to avoid spamming the error log when the resolved taunt timer offsets turn out
// to be wrong at run time (see AreTauntTimersPlausible).
bool g_LoggedImplausibleTauntTimers;

// Set only for the synchronous CTFPlayer::StopTaunt call that
// CTFPlayerShared::OnRemoveTaunting makes while we drop the taunting condition, so the
// taunt scene and prop survive the cancellation (2013 airborne taunt cancel).
bool g_StopTauntSuppressed[MAXPLAYERS+1];

enum struct Player_t
{
	bool slide_override;
	bool special_taunt;
	float taunt_start_time;

	// The taunting condition was dropped while airborne. The taunt scene, prop and sound
	// loop stay alive until cancel_end_time.
	bool cancel_active;
	float cancel_end_time;

	void ResetBools()
	{
		this.slide_override = false;
		this.special_taunt = false;
	}
	void Reset()
	{
		this.ResetBools();
		this.taunt_start_time = 0.0;
		this.cancel_active = false;
		this.cancel_end_time = 0.0;
	}
}
Player_t g_Players[MAXPLAYERS+1];

public void OnPluginStart()
{
	cvar_enable = CreateConVar("sm_oldtaunt_enable", "1", "Enable old taunt mechanics? (master toggle)", _, true, 0.0, true, 1.0);
	cvar_slide_time = CreateConVar("sm_oldtaunt_slide_time", "1.0", "Time window for taunt sliding. Set to 0 to disable sliding, set to -1 for no limit", _, true, -1.0);
	cvar_slide_special = CreateConVar("sm_oldtaunt_slide_special", "0", "Should special taunts (high five, phlog, eureka) be affected by taunt sliding?", _, true, 0.0, true, 1.0);
	cvar_no_delay = CreateConVar("sm_oldtaunt_no_delay", "1", "Allow taunting immediately after a taunt is canceled?", _, true, 0.0, true, 1.0);
	cvar_cancel_move = CreateConVar("sm_oldtaunt_cancel_move", "1", "Keep the taunt scene, prop and sound going when becoming airborne would cancel the taunt, while letting the player move and attack?", _, true, 0.0, true, 1.0);

	AutoExecConfig(true, PLUGIN_FILE_NAME);
	HookEvent("player_death", Event_PlayerDeath);

	GameData conf = LoadGameConfigFile(PLUGIN_FILE_NAME);
	if (conf == null)
	{
		SetFailState("Could not load gamedata file \"%s\".", PLUGIN_FILE_NAME);
	}
	detour_CTFPlayer_CanMoveDuringTaunt = DynamicDetour.FromConf(conf, "CTFPlayer::CanMoveDuringTaunt");
	detour_CTFPlayer_TFPlayerThink = DynamicDetour.FromConf(conf, "CTFPlayer::TFPlayerThink");
	detour_CTFPlayer_StopTaunt = DynamicDetour.FromConf(conf, "CTFPlayer::StopTaunt");
	offset_CTFPlayer_m_flTauntNextStartTime = conf.GetOffset("CTFPlayer.m_flTauntNextStartTime");
	offset_CTFPlayer_m_flTauntRemoveTime = conf.GetOffset("CTFPlayer.m_flTauntRemoveTime");
	delta_CTFPlayer_m_iSpawnCounterMinusTauntNextStartTime = conf.GetOffset("CTFPlayer.m_iSpawnCounterMinusTauntNextStartTime");
	delta_CTFPlayer_m_iSpawnCounterMinusTauntRemoveTime = conf.GetOffset("CTFPlayer.m_iSpawnCounterMinusTauntRemoveTime");
	delta_CTFPlayer_m_iSpawnCounterMinusVehicleReverseTime = conf.GetOffset("CTFPlayer.m_iSpawnCounterMinusVehicleReverseTime");

	StartPrepSDKCall(SDKCall_Entity);
	if (!PrepSDKCall_SetFromConf(conf, SDKConf_Signature, "CTFPlayer::StopTaunt"))
	{
		SetFailState("Failed to prepare sdkcall_CTFPlayer_StopTaunt");
	}
	PrepSDKCall_AddParameter(SDKType_Bool, SDKPass_Plain);
	sdkcall_CTFPlayer_StopTaunt = EndPrepSDKCall();
	delete conf;

	if (detour_CTFPlayer_CanMoveDuringTaunt == null) SetFailState("Failed to create detour_CTFPlayer_CanMoveDuringTaunt");
	if (detour_CTFPlayer_TFPlayerThink == null) SetFailState("Failed to create detour_CTFPlayer_TFPlayerThink");
	if (detour_CTFPlayer_StopTaunt == null) SetFailState("Failed to create detour_CTFPlayer_StopTaunt");
	if (sdkcall_CTFPlayer_StopTaunt == null) SetFailState("Failed to create sdkcall_CTFPlayer_StopTaunt");
	if (offset_CTFPlayer_m_flTauntNextStartTime == -1) SetFailState("Failed to get offset_CTFPlayer_m_flTauntNextStartTime");
	if (offset_CTFPlayer_m_flTauntRemoveTime == -1) SetFailState("Failed to get offset_CTFPlayer_m_flTauntRemoveTime");
	if (delta_CTFPlayer_m_iSpawnCounterMinusTauntNextStartTime == -1) SetFailState("Failed to get delta_CTFPlayer_m_iSpawnCounterMinusTauntNextStartTime");
	if (delta_CTFPlayer_m_iSpawnCounterMinusTauntRemoveTime == -1) SetFailState("Failed to get delta_CTFPlayer_m_iSpawnCounterMinusTauntRemoveTime");
	if (delta_CTFPlayer_m_iSpawnCounterMinusVehicleReverseTime == -1) SetFailState("Failed to get delta_CTFPlayer_m_iSpawnCounterMinusVehicleReverseTime");

	ResolveTauntTimerOffsets();

	offset_CTFPlayer_m_bIsTeleportingUsingEurekaEffect = FindSendPropInfo("CTFPlayer", "m_flKartNextAvailableBoost") + 8;

	detour_CTFPlayer_CanMoveDuringTaunt.Enable(Hook_Post, DetourCallback_CTFPlayer_CanMoveDuringTaunt_Post);
	detour_CTFPlayer_TFPlayerThink.Enable(Hook_Pre, DetourCallback_CTFPlayer_TFPlayerThink_Pre);
	detour_CTFPlayer_StopTaunt.Enable(Hook_Pre, DetourCallback_CTFPlayer_StopTaunt_Pre);

	LogMessage("\"%s\" has loaded.", PLUGIN_NAME);
}

// The gamedata offsets are the fallback: when the anchor is not where it is expected to be,
// the absolute offsets (which the maintainer keeps current for TF2 updates) are still used.
void ResolveTauntTimerOffsets()
{
	int gamedata_next_start = offset_CTFPlayer_m_flTauntNextStartTime;
	int gamedata_remove_time = offset_CTFPlayer_m_flTauntRemoveTime;

	int offset_spawn_counter = FindSendPropInfo("CTFPlayer", "m_iSpawnCounter");
	int offset_vehicle_reverse = FindSendPropInfo("CTFPlayer", "m_flVehicleReverseTime");
	int anchor_span = offset_spawn_counter - offset_vehicle_reverse;

	if (
		offset_spawn_counter == -1 ||
		offset_vehicle_reverse == -1 ||
		anchor_span != delta_CTFPlayer_m_iSpawnCounterMinusVehicleReverseTime
	) {
		LogError(
			"Could not resolve the taunt timer anchor (m_iSpawnCounter %d, m_flVehicleReverseTime %d, span %d, expected %d), falling back to the gamedata offsets",
			offset_spawn_counter,
			offset_vehicle_reverse,
			anchor_span,
			delta_CTFPlayer_m_iSpawnCounterMinusVehicleReverseTime
		);
	}
	else
	{
		int next_start = offset_spawn_counter - delta_CTFPlayer_m_iSpawnCounterMinusTauntNextStartTime;
		int remove_time = offset_spawn_counter - delta_CTFPlayer_m_iSpawnCounterMinusTauntRemoveTime;

		if (next_start != gamedata_next_start || remove_time != gamedata_remove_time)
		{
			LogError(
				"Taunt timer offsets derived from m_iSpawnCounter (next start %d, remove %d) disagree with gamedata (next start %d, remove %d), using the derived ones",
				next_start,
				remove_time,
				gamedata_next_start,
				gamedata_remove_time
			);
		}

		offset_CTFPlayer_m_flTauntNextStartTime = next_start;
		offset_CTFPlayer_m_flTauntRemoveTime = remove_time;
	}

	offset_CTFPlayer_m_flTauntStartTime = offset_CTFPlayer_m_flTauntNextStartTime - 4;

	LogMessage(
		"Taunt timers: start %d, next start %d, remove %d",
		offset_CTFPlayer_m_flTauntStartTime,
		offset_CTFPlayer_m_flTauntNextStartTime,
		offset_CTFPlayer_m_flTauntRemoveTime
	);
}

public void OnGameFrame()
{
	static int frame;
	if (
		cvar_enable.BoolValue &&
		frame % 66 == 0 // every second
	) {
		static ConVar tf_allow_sliding_taunt;
		if (tf_allow_sliding_taunt == null)
		{
			tf_allow_sliding_taunt = FindConVar("tf_allow_sliding_taunt");
		}
		else
		{
			tf_allow_sliding_taunt.BoolValue = false; // force this false as it interferes with our logic
		}
	}
	frame++;
}

public void TF2_OnConditionAdded(int client, TFCond condition)
{
	if (
		cvar_enable.BoolValue &&
		condition == TFCond_Taunting
	) {
		// A new taunt takes over the scene, so drop the leftover cancel state without
		// calling StopTaunt (that would stop the scene the new taunt just started).
		if (g_Players[client].cancel_active)
		{
			g_Players[client].cancel_active = false;
			g_Players[client].cancel_end_time = 0.0;
		}

		g_Players[client].taunt_start_time = GetGameTime();

		// Allow taunting immediately if a previous taunt was canceled, but only write once
		// the resolved offsets have been confirmed to hold the taunt timers.
		if (
			cvar_no_delay.BoolValue &&
			AreTauntTimersPlausible(client)
		) {
			SetEntDataFloat(client, offset_CTFPlayer_m_flTauntNextStartTime, g_Players[client].taunt_start_time);
		}

		g_Players[client].special_taunt = (
			GetEntProp(client, Prop_Send, "m_bIsReadyToHighFive") ||
			GetEntData(client, offset_CTFPlayer_m_bIsTeleportingUsingEurekaEffect, 1)
		);

		if (
			TF2_GetPlayerClass(client) == TFClass_Pyro &&
			GetEntProp(client, Prop_Send, "m_bRageDraining") &&
			GetEntProp(client, Prop_Send, "m_iTauntItemDefIndex") == -1
		) {
			g_Players[client].special_taunt |= true;
		}
	}
}

public void TF2_OnConditionRemoved(int client, TFCond condition)
{
	if (condition == TFCond_Taunting)
	{
		g_Players[client].ResetBools();
	}
}

// Guards the write in TF2_OnConditionAdded: OnTauntSucceeded has just set these fields, so
// they must look like a live taunt. Refusing to write keeps a wrong offset from corrupting
// an unrelated member, and the comparison also rejects NaN.
bool AreTauntTimersPlausible(int client)
{
	float now = GetGameTime();
	float taunt_start = GetEntDataFloat(client, offset_CTFPlayer_m_flTauntStartTime);
	float taunt_next_start = GetEntDataFloat(client, offset_CTFPlayer_m_flTauntNextStartTime);

	bool plausible = (
		taunt_start > 0.0 &&
		taunt_start <= now + 0.1 &&
		taunt_next_start > taunt_start &&
		taunt_next_start > now &&
		taunt_next_start <= now + 20.0
	);

	if (!plausible && !g_LoggedImplausibleTauntTimers)
	{
		g_LoggedImplausibleTauntTimers = true;
		LogError(
			"Taunt timers at the resolved offsets look wrong (start %.2f, next start %.2f, now %.2f), skipping sm_oldtaunt_no_delay",
			taunt_start,
			taunt_next_start,
			now
		);
	}

	return plausible;
}

public void OnClientPutInServer(int client)
{
	g_StopTauntSuppressed[client] = false;
	g_Players[client].Reset();
}

public void OnClientDisconnect(int client)
{
	g_StopTauntSuppressed[client] = false;
	g_Players[client].Reset();
}

public void Event_PlayerDeath(Event event, const char[] name, bool dontBroadcast)
{
	int client = GetClientOfUserId(event.GetInt("userid"));
	if (client >= 1 && client <= MaxClients)
	{
		FinishTauntCancel(client);
	}
}

// Taunt sliding historically occurred because of network latency. Upon initiating a taunt,
// the client would cease movement inputs but the server still allowed movement inputs
// to be processed when taunting.
bool IsTauntSlideActive(int client)
{
	if (!cvar_enable.BoolValue || !IsClientInGame(client) || IsFakeClient(client))
	{
		return false;
	}

	float slide_time = cvar_slide_time.FloatValue;
	if (slide_time == 0.0)
	{
		return false;
	}

	if (!cvar_slide_special.BoolValue && g_Players[client].special_taunt)
	{
		return false;
	}

	if (
		!TF2_IsPlayerInCondition(client, TFCond_Taunting) &&
		!TF2_IsPlayerInCondition(client, TFCond_HalloweenThriller)
	) {
		return false;
	}

	return (slide_time == -1.0) || ((GetGameTime() - g_Players[client].taunt_start_time) < slide_time);
}

public void OnPlayerRunCmdPre(
	int client, int buttons, int impulse, const float vel[3], const float angles[3],
	int weapon, int subtype, int cmdnum, int tickcount, int seed, const int mouse[2]
) {
	g_Players[client].slide_override = IsTauntSlideActive(client);
}

// CTFPlayer::PlayerRunCommand strips taunting movement inputs when
// CanMoveDuringTaunt() is false. The narrow override preserves the historical taunt slide
// window and is consumed once for the current PlayerRunCommand call.
MRESReturn DetourCallback_CTFPlayer_CanMoveDuringTaunt_Post(int client, DHookReturn ret)
{
	if (g_Players[client].slide_override)
	{
		g_Players[client].slide_override = false;
		ret.Value = true;
		return MRES_Override;
	}

	return MRES_Ignored;
}

// Modern TFPlayerThink cancels a taunt once the taunter is airborne: it calls CancelTaunt,
// which removes TF_COND_TAUNTING and, through CTFPlayerShared::OnRemoveTaunting, stops the
// taunt scene. 2013 only lost the condition, so the taunt kept running while movement and
// combat resumed. Reproduce that by dropping the condition ourselves and keeping the scene,
// prop and sound loop alive until the taunt would have ended.
//
// The taunt pose cannot be kept for the taunting player: C_TFPlayer::ClientThink resets
// GESTURE_SLOT_VCD every frame while IsTaunting() is false, and IsTaunting() is only
// TF_COND_TAUNTING. The taunt camera is therefore not forced either (m_nForceTauntCam), as
// the player would sit in third person watching a model that is not taunting. Everyone else
// still sees the taunt animation, because C_TFPlayer::StopGestureSceneEvent deliberately
// leaves the gesture alone for scenes without a LOOP event.
bool IsEligibleRegularFiniteTaunt(int client)
{
	if (
		!cvar_enable.BoolValue ||
		!cvar_cancel_move.BoolValue ||
		!IsClientInGame(client) ||
		!IsPlayerAlive(client) ||
		g_Players[client].special_taunt
	) {
		return false;
	}

	if (!TF2_IsPlayerInCondition(client, TFCond_Taunting))
	{
		return false;
	}

	// Taunts that allow movement are not canceled by becoming airborne in the first place.
	if (GetEntProp(client, Prop_Send, "m_bAllowMoveDuringTaunt"))
	{
		return false;
	}

	// Standard weapon taunts only: excludes special (high five, partner, phlog, eureka)
	// and press-and-hold (TAUNT_LONG) taunts.
	return GetEntProp(client, Prop_Send, "m_iTauntIndex") == TAUNT_BASE_WEAPON;
}

void CancelTauntKeepScene(int client)
{
	float now = GetGameTime();
	float remove_time = GetEntDataFloat(client, offset_CTFPlayer_m_flTauntRemoveTime);
	if (remove_time > now + 10.0 || !(remove_time > now))
	{
		remove_time = now + 2.0;
	}

	g_Players[client].cancel_active = true;
	g_Players[client].cancel_end_time = remove_time;

	// OnRemoveTaunting's StopTaunt call would stop the scene and remove the prop. Keep
	// them; FinishTauntCancel stops the taunt once it would have finished naturally.
	g_StopTauntSuppressed[client] = true;
	TF2_RemoveCondition(client, TFCond_Taunting);
	g_StopTauntSuppressed[client] = false;
}

void FinishTauntCancel(int client)
{
	if (!g_Players[client].cancel_active)
	{
		return;
	}

	g_Players[client].cancel_active = false;
	g_Players[client].cancel_end_time = 0.0;

	if (!IsClientInGame(client))
	{
		return;
	}

	// Stops the kept-alive taunt scene, removes its prop and restores the FOV.
	SDKCall(sdkcall_CTFPlayer_StopTaunt, client, true);
}

MRESReturn DetourCallback_CTFPlayer_TFPlayerThink_Pre(int client)
{
	if (g_Players[client].cancel_active)
	{
		if (!IsPlayerAlive(client) || GetGameTime() >= g_Players[client].cancel_end_time)
		{
			FinishTauntCancel(client);
		}

		return MRES_Ignored;
	}

	if (
		IsEligibleRegularFiniteTaunt(client) &&
		GetEntPropEnt(client, Prop_Send, "m_hGroundEntity") == -1 &&
		GetEntProp(client, Prop_Data, "m_nWaterLevel") == 0
	) {
		CancelTauntKeepScene(client);
	}

	return MRES_Ignored;
}

MRESReturn DetourCallback_CTFPlayer_StopTaunt_Pre(int client, DHookParam params)
{
	if (client >= 1 && client <= MaxClients && g_StopTauntSuppressed[client])
	{
		return MRES_Supercede;
	}

	return MRES_Ignored;
}
