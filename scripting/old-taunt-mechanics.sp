#pragma semicolon true
#pragma newdecls required

#include <sourcemod>
#include <sdkhooks>
#include <sdktools>
#include <dhooks>
#include <tf2>
#include <tf2_stocks>
#include <tf2utils>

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

// Matches the client's cl_sidespeed, the value the client puts in sidemove before it
// zeroes the field out for a taunt. The movement code clamps it to the class max speed,
// so only the magnitude matters.
#define TAUNT_STRAFE_SPEED 450.0

ConVar cvar_enable;
ConVar cvar_slide_time;
ConVar cvar_slide_special;
ConVar cvar_no_delay;

DynamicDetour detour_CTFPlayer_CanMoveDuringTaunt;
DynamicDetour detour_CTFPlayer_TFPlayerThink;
DynamicDetour detour_CTFPlayer_StopTaunt;
DynamicDetour detour_CTFGameMovement_TauntMove;
DynamicDetour detour_CTFPlayerShared_RemoveCond;

// Client whose command is currently being processed. OnPlayerRunCmdPre runs at the top of
// that player's CTFPlayer::PlayerRunCommand and CTFGameMovement::TauntMove is reached from
// inside the same call, so the movement hook below can tell who it is moving.
int g_CurrentCommandClient;

int offset_CTFPlayer_m_flTauntNextStartTime;
int offset_CTFPlayer_m_bIsTeleportingUsingEurekaEffect;

enum struct Player_t
{
	bool move_override;
	bool special_taunt;
	float taunt_start_time;

	// Movement input is allowed for the active taunt-slide window. It makes
	// CTFGameMovement::TauntMove leave the command's move values alone.
	bool taunt_movement_allowed;

	// Call-context flags connect TFPlayerThink -> CancelTaunt -> StopTaunt.
	// They are not retained outside the synchronous hook chain.
	bool tfplayerthink_airborne;
	bool stoptaunt_from_think;
	bool taunting_before_stoptaunt;
	int taunt_index_before_stoptaunt;
	int taunt_concept_before_stoptaunt;
	bool allow_move_before_stoptaunt;
	float taunt_move_speed_before_stoptaunt;
	float taunt_move_accel_before_stoptaunt;
	float taunt_remove_time;
	float current_taunt_move_speed_before_stoptaunt;
	int active_taunt_slot_before_stoptaunt;
	int taunt_item_def_before_stoptaunt;
	bool suppress_taunt_removecond;

	void ResetBools()
	{
		this.move_override = false;
		this.special_taunt = false;
		this.taunt_movement_allowed = false;
		this.tfplayerthink_airborne = false;
		this.stoptaunt_from_think = false;
		this.taunting_before_stoptaunt = false;
		this.taunt_index_before_stoptaunt = -1;
		this.taunt_concept_before_stoptaunt = 0;
		this.allow_move_before_stoptaunt = false;
		this.taunt_move_speed_before_stoptaunt = 0.0;
		this.taunt_move_accel_before_stoptaunt = 0.0;
		this.taunt_remove_time = 0.0;
		this.current_taunt_move_speed_before_stoptaunt = 0.0;
		this.active_taunt_slot_before_stoptaunt = -1;
		this.taunt_item_def_before_stoptaunt = -1;
		this.suppress_taunt_removecond = false;
	}
	void Reset()
	{
		this.ResetBools();
		this.taunt_start_time = 0.0;
	}
}
Player_t g_Players[MAXPLAYERS+1];

public void OnPluginStart()
{
	cvar_enable = CreateConVar("sm_oldtaunt_enable", "1", "Enable old taunt mechanics? (master toggle)", _, true, 0.0, true, 1.0);
	cvar_slide_time = CreateConVar("sm_oldtaunt_slide_time", "1.0", "Time window for taunt sliding. Set to 0 to disable sliding, set to -1 for no limit", _, true, -1.0);
	cvar_slide_special = CreateConVar("sm_oldtaunt_slide_special", "0", "Should special taunts (high five, phlog, eureka) be affected by taunt sliding?", _, true, 0.0, true, 1.0);
	cvar_no_delay = CreateConVar("sm_oldtaunt_no_delay", "1", "Allow taunting immediately after a taunt is canceled?", _, true, 0.0, true, 1.0);

	AutoExecConfig(true, PLUGIN_FILE_NAME);

	GameData conf = LoadGameConfigFile(PLUGIN_FILE_NAME);
	if (conf == null)
	{
		SetFailState("Could not load gamedata file \"%s\".", PLUGIN_FILE_NAME);
	}
	detour_CTFPlayer_CanMoveDuringTaunt = DynamicDetour.FromConf(conf, "CTFPlayer::CanMoveDuringTaunt");
	detour_CTFPlayer_TFPlayerThink = DynamicDetour.FromConf(conf, "CTFPlayer::TFPlayerThink");
	detour_CTFPlayer_StopTaunt = DynamicDetour.FromConf(conf, "CTFPlayer::StopTaunt");
	detour_CTFGameMovement_TauntMove = DynamicDetour.FromConf(conf, "CTFGameMovement::TauntMove");
	GameData smconf = LoadGameConfigFile("sm-tf2.games");
	detour_CTFPlayerShared_RemoveCond = DynamicDetour.FromConf(smconf, "CTFPlayerShared::RemoveCond");
	delete smconf;
	offset_CTFPlayer_m_flTauntNextStartTime = conf.GetOffset("CTFPlayer.m_flTauntNextStartTime");
	delete conf;

	if (detour_CTFPlayer_CanMoveDuringTaunt == null) SetFailState("Failed to create detour_CTFPlayer_CanMoveDuringTaunt");
	if (detour_CTFPlayer_TFPlayerThink == null) SetFailState("Failed to create detour_CTFPlayer_TFPlayerThink");
	if (detour_CTFPlayer_StopTaunt == null) SetFailState("Failed to create detour_CTFPlayer_StopTaunt");
	if (detour_CTFGameMovement_TauntMove == null) SetFailState("Failed to create detour_CTFGameMovement_TauntMove");
	if (detour_CTFPlayerShared_RemoveCond == null) SetFailState("Failed to create detour_CTFPlayerShared_RemoveCond");
	if (offset_CTFPlayer_m_flTauntNextStartTime == -1) SetFailState("Failed to get offset_CTFPlayer_m_flTauntNextStartTime");

	offset_CTFPlayer_m_bIsTeleportingUsingEurekaEffect = FindSendPropInfo("CTFPlayer", "m_flKartNextAvailableBoost") + 8;

	detour_CTFPlayer_CanMoveDuringTaunt.Enable(Hook_Post, DetourCallback_CTFPlayer_CanMoveDuringTaunt_Post);
	detour_CTFPlayer_TFPlayerThink.Enable(Hook_Pre, DetourCallback_CTFPlayer_TFPlayerThink_Pre);
	detour_CTFPlayer_TFPlayerThink.Enable(Hook_Post, DetourCallback_CTFPlayer_TFPlayerThink_Post);
	detour_CTFPlayer_StopTaunt.Enable(Hook_Pre, DetourCallback_CTFPlayer_StopTaunt_Pre);
	detour_CTFPlayer_StopTaunt.Enable(Hook_Post, DetourCallback_CTFPlayer_StopTaunt_Post);
	detour_CTFGameMovement_TauntMove.Enable(Hook_Pre, DetourCallback_CTFGameMovement_TauntMove);
	detour_CTFPlayerShared_RemoveCond.Enable(Hook_Pre, DetourCallback_CTFPlayerShared_RemoveCond_Pre);

	LogMessage("\"%s\" has loaded.", PLUGIN_NAME);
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
		g_Players[client].taunt_start_time = GetGameTime();
		g_Players[client].taunt_remove_time = GetEntDataFloat(client, offset_CTFPlayer_m_flTauntNextStartTime);

		// Allow taunting immediately if a previous taunt was canceled
		if (cvar_no_delay.BoolValue)
		{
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
		// StopTaunt is what normally puts this back, but the airborne path supercedes it,
		// so reset the switch here to keep the next taunt on the engine's default.
		SetEntProp(client, Prop_Send, "m_bAllowMoveDuringTaunt", 0);

		g_Players[client].suppress_taunt_removecond = false;
		g_Players[client].ResetBools();
	}
}

public void OnClientPutInServer(int client)
{
	g_Players[client].Reset();
}

// Taunt sliding historically occurred because of network latency. Upon initiating a taunt,
// the client would cease movement inputs but the server still allowed movement inputs
// to be processed when taunting.
public void OnPlayerRunCmdPre(
	int client, int buttons, int impulse, const float vel[3], const float angles[3],
	int weapon, int subtype, int cmdnum, int tickcount, int seed, const int mouse[2]
) {
	g_CurrentCommandClient = client;
	g_Players[client].move_override = false;

	if (
		cvar_enable.BoolValue &&
		IsClientInGame(client) &&
		!IsFakeClient(client)
	) {
		bool taunting = (
			TF2_IsPlayerInCondition(client, TFCond_Taunting) ||
			TF2_IsPlayerInCondition(client, TFCond_HalloweenThriller)
		);
		bool special_allowed = cvar_slide_special.BoolValue || !g_Players[client].special_taunt;
		float slide_time = cvar_slide_time.FloatValue;
		bool within_slide_window = (
			slide_time == -1.0 ||
			(GetGameTime() - g_Players[client].taunt_start_time) < slide_time
		);

		if (taunting && special_allowed && slide_time != 0.0 && within_slide_window)
		{
			g_Players[client].move_override = true;
		}
	}
}

// CTFPlayer::PlayerRunCommand zeroes a taunting player's movement input while
// CanMoveDuringTaunt() is false. The slide was the latency gap between the server
// starting the taunt and the client learning about it, during which the client is still
// filling in a full command, so keep letting those inputs through for a short window.
// This first call consumes the flag, which leaves CTFGameMovement::TauntMove (which asks
// the same question later in the same command) seeing the engine's own answer; the
// airborne slide bypasses TauntMove separately.
MRESReturn DetourCallback_CTFPlayer_CanMoveDuringTaunt_Post(int client, DHookReturn ret)
{
	if (
		cvar_enable.BoolValue &&
		g_Players[client].move_override
	) {
		g_Players[client].move_override = false;

		// Only allow slide for a short time after taunt starts
		float slide_time = cvar_slide_time.FloatValue;
		if (
			slide_time == -1.0 ||
			(GetGameTime() - g_Players[client].taunt_start_time) < slide_time
		) {
			ret.Value = true;
			return MRES_Override;
		}
	}
	return MRES_Ignored;
}

// TFPlayerThink is where modern TF2 decides that an airborne taunt is canceled.
// Mark only the current function invocation; the StopTaunt hook below needs this
// context to distinguish this cancellation path from ordinary taunt cleanup.
MRESReturn DetourCallback_CTFPlayer_TFPlayerThink_Pre(int client)
{
	g_Players[client].tfplayerthink_airborne = false;

	if (
		cvar_enable.BoolValue &&
		IsClientInGame(client) &&
		IsPlayerAlive(client) &&
		TF2_IsPlayerInCondition(client, TFCond_Taunting) &&
		GetEntPropEnt(client, Prop_Send, "m_hGroundEntity") == -1 &&
		GetEntProp(client, Prop_Data, "m_nWaterLevel") == 0
	) {
		g_Players[client].tfplayerthink_airborne = true;

		// This think cancels an airborne taunt unless CanMoveDuringTaunt() is true.
		// m_bAllowMoveDuringTaunt is the engine's own "this taunt takes movement input"
		// switch, and it is networked: with it set the cancel is skipped and the client
		// keeps sending its move buttons instead of zeroing them.
		bool should_slide = ShouldSlideTaunt(client);
		SetEntProp(client, Prop_Send, "m_bAllowMoveDuringTaunt", should_slide ? 1 : 0);

		// Only actually move the player when the slide is enabled for this taunt.
		g_Players[client].taunt_movement_allowed = should_slide;
	}

	return MRES_Ignored;
}

MRESReturn DetourCallback_CTFPlayer_TFPlayerThink_Post(int client)
{
	// StopTaunt_Pre returns MRES_Supercede and leaves the taunt scene intact.
	// Clear both call-context flags here so no state leaks past this think call.
	g_Players[client].tfplayerthink_airborne = false;
	g_Players[client].stoptaunt_from_think = false;
	return MRES_Ignored;
}

// The modern implementation of StopTaunt resets substantially more state than the
// 2013 function. This pre/post pair is the skeleton for preserving taunt state while
// still allowing the engine to stop the scripted scene and taunt prop.
MRESReturn DetourCallback_CTFPlayer_StopTaunt_Pre(int client, DHookParam params)
{
	g_Players[client].stoptaunt_from_think = g_Players[client].tfplayerthink_airborne;
	if (!g_Players[client].stoptaunt_from_think)
	{
		return MRES_Ignored;
	}

	g_Players[client].taunting_before_stoptaunt = TF2_IsPlayerInCondition(client, TFCond_Taunting);
	g_Players[client].suppress_taunt_removecond = g_Players[client].taunting_before_stoptaunt;

	// Setting m_bAllowMoveDuringTaunt already keeps this branch from running for an
	// ordinary taunt; it still runs for the taunts CanMoveDuringTaunt() never allows input
	// on (partner taunts, competitive countdown). The 2013 function left the condition and
	// the scene alive there, so supercede modern StopTaunt instead of running its cleanup.
	return MRES_Supercede;
}

MRESReturn DetourCallback_CTFPlayer_StopTaunt_Post(int client)
{
	// Superceded calls do not execute modern StopTaunt, so there is no cleanup to
	// reverse. TFPlayerThink_Post clears the call-context flags at its return.
	g_Players[client].stoptaunt_from_think = false;
	return MRES_Ignored;
}

// Whether this taunt should be allowed to move the player at all.
bool ShouldSlideTaunt(int client)
{
	if (!cvar_enable.BoolValue)
	{
		return false;
	}

	// 0 means sliding is off entirely, matching sm_oldtaunt_slide_time's help text.
	if (cvar_slide_time.FloatValue == 0.0)
	{
		return false;
	}

	return cvar_slide_special.BoolValue || !g_Players[client].special_taunt;
}

// CTFGameMovement::TauntMove is the modern pass that owns taunt movement: for an
// ordinary taunt GetTauntMoveSpeed() is 0, so it overwrites the command's wish velocity
// (and the move speed it is clamped to) with nothing and the taunter cannot move at all.
// 2013 had no such pass, so bypass it and let the command's own move values through.
MRESReturn DetourCallback_CTFGameMovement_TauntMove(Address pThis, DHookReturn ret)
{
	int client = g_CurrentCommandClient;
	if (
		client >= 1 &&
		client <= MaxClients &&
		g_Players[client].taunt_movement_allowed &&
		TF2_IsPlayerInCondition(client, TFCond_Taunting)
	) {
		ret.Value = false;
		return MRES_Supercede;
	}

	return MRES_Ignored;
}

// The client zeroes sidemove itself while taunting even when movement is allowed (it uses
// it to turn the taunt camera instead), but it still sends the strafe buttons, so rebuild
// the sideways part of the command from them.
public Action OnPlayerRunCmd(
	int client, int &buttons, int &impulse, float vel[3], float angles[3],
	int &weapon, int &subtype, int &cmdnum, int &tickcount, int &seed, int mouse[2]
) {
	if (!g_Players[client].taunt_movement_allowed)
	{
		return Plugin_Continue;
	}

	bool moving_forward = (buttons & IN_FORWARD) != 0;
	bool moving_back = (buttons & IN_BACK) != 0;
	if (moving_forward != moving_back)
	{
		vel[0] = moving_forward ? TAUNT_STRAFE_SPEED : -TAUNT_STRAFE_SPEED;
	}

	bool left = (buttons & IN_MOVELEFT) != 0;
	bool right = (buttons & IN_MOVERIGHT) != 0;
	if (left != right)
	{
		vel[1] = right ? TAUNT_STRAFE_SPEED : -TAUNT_STRAFE_SPEED;
	}

	return Plugin_Continue;
}

// CTFPlayerShared::RemoveCond is invoked from the shared-condition updater. While
// recreating the 2013 airborne-taunt split, suppress the modern OnRemoveTaunting
// path so TF_COND_TAUNTING is not removed by this cancellation.
MRESReturn DetourCallback_CTFPlayerShared_RemoveCond_Pre(Address pThis, DHookParam params)
{
	int client = TF2Util_GetPlayerFromSharedAddress(pThis);
	if (
		client >= 1 &&
		client <= MaxClients &&
		IsClientInGame(client) &&
		cvar_enable.BoolValue &&
		g_Players[client].suppress_taunt_removecond
	) {
		TFCond cond = params.Get(1);
		if (cond == TFCond_Taunting)
		{
			float remove_time = g_Players[client].taunt_remove_time;
			if (remove_time <= 0.0)
			{
				remove_time = GetEntDataFloat(client, offset_CTFPlayer_m_flTauntNextStartTime);
			}

			if (GetGameTime() < remove_time)
			{
				return MRES_Supercede;
			}

			g_Players[client].suppress_taunt_removecond = false;
		}
	}

	return MRES_Ignored;
}

stock bool StrStartsWith(const char[] str, const char[] prefix)
{
	return strncmp(str, prefix, strlen(prefix)) == 0;
}
