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

// Matches the client's cl_sidespeed, the value the client puts in sidemove before it
// zeroes the field out for a taunt. The movement code clamps it to the class max speed,
// so only the magnitude matters.
#define TAUNT_STRAFE_SPEED 450.0

ConVar cvar_enable;
ConVar cvar_cancel_move;
ConVar cvar_slide_time;
ConVar cvar_slide_special;
ConVar cvar_no_delay;

DynamicDetour detour_CTFPlayer_CanMoveDuringTaunt;
DynamicDetour detour_CTFPlayer_TFPlayerThink;
DynamicDetour detour_CTFGameMovement_TauntMove;

// Client whose command is currently being processed. OnPlayerRunCmdPre runs at the top of
// that player's CTFPlayer::PlayerRunCommand and CTFGameMovement::TauntMove is reached from
// inside the same call, so the movement hook below can tell who it is moving.
int g_CurrentCommandClient;

int offset_CTFPlayer_m_flTauntNextStartTime;
int offset_CTFPlayer_m_bIsTeleportingUsingEurekaEffect;

enum struct Player_t
{
	bool slide_override;
	bool special_taunt;
	float taunt_start_time;

	// Movement input is allowed for the active taunt-slide window. It makes
	// CTFGameMovement::TauntMove leave the command's move values alone.
	bool taunt_movement_allowed;

	void ResetBools()
	{
		this.slide_override = false;
		this.special_taunt = false;
		this.taunt_movement_allowed = false;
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
	cvar_cancel_move = CreateConVar("sm_oldtaunt_cancel_move", "1", "If a taunt would be canceled by becoming airborne, keep the taunt animation but allow movement?", _, true, 0.0, true, 1.0);

	AutoExecConfig(true, PLUGIN_FILE_NAME);

	GameData conf = LoadGameConfigFile(PLUGIN_FILE_NAME);
	if (conf == null)
	{
		SetFailState("Could not load gamedata file \"%s\".", PLUGIN_FILE_NAME);
	}
	detour_CTFPlayer_CanMoveDuringTaunt = DynamicDetour.FromConf(conf, "CTFPlayer::CanMoveDuringTaunt");
	detour_CTFPlayer_TFPlayerThink = DynamicDetour.FromConf(conf, "CTFPlayer::TFPlayerThink");
	detour_CTFGameMovement_TauntMove = DynamicDetour.FromConf(conf, "CTFGameMovement::TauntMove");
	offset_CTFPlayer_m_flTauntNextStartTime = conf.GetOffset("CTFPlayer.m_flTauntNextStartTime");
	delete conf;

	if (detour_CTFPlayer_CanMoveDuringTaunt == null) SetFailState("Failed to create detour_CTFPlayer_CanMoveDuringTaunt");
	if (detour_CTFPlayer_TFPlayerThink == null) SetFailState("Failed to create detour_CTFPlayer_TFPlayerThink");
	if (detour_CTFGameMovement_TauntMove == null) SetFailState("Failed to create detour_CTFGameMovement_TauntMove");
	if (offset_CTFPlayer_m_flTauntNextStartTime == -1) SetFailState("Failed to get offset_CTFPlayer_m_flTauntNextStartTime");

	offset_CTFPlayer_m_bIsTeleportingUsingEurekaEffect = FindSendPropInfo("CTFPlayer", "m_flKartNextAvailableBoost") + 8;

	detour_CTFPlayer_CanMoveDuringTaunt.Enable(Hook_Post, DetourCallback_CTFPlayer_CanMoveDuringTaunt_Post);
	detour_CTFPlayer_TFPlayerThink.Enable(Hook_Pre, DetourCallback_CTFPlayer_TFPlayerThink_Pre);
	detour_CTFGameMovement_TauntMove.Enable(Hook_Pre, DetourCallback_CTFGameMovement_TauntMove);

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
	g_CurrentCommandClient = client;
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

bool IsEligibleRegularFiniteTaunt(int client)
{
	if (!cvar_enable.BoolValue || !cvar_cancel_move.BoolValue || !IsClientInGame(client) || !IsPlayerAlive(client))
	{
		return false;
	}

	if (!TF2_IsPlayerInCondition(client, TFCond_Taunting))
	{
		return false;
	}

	if (GetEntProp(client, Prop_Send, "m_bAllowMoveDuringTaunt"))
	{
		return false;
	}

	return true;
}

// Modern TFPlayerThink cancels an airborne taunt. Keep it alive and allow normal taunt
// movement by setting m_bAllowMoveDuringTaunt; TF_COND_TAUNTING remains intact.
MRESReturn DetourCallback_CTFPlayer_TFPlayerThink_Pre(int client)
{
	if (
		!g_Players[client].taunt_movement_allowed &&
		IsEligibleRegularFiniteTaunt(client) &&
		GetEntPropEnt(client, Prop_Send, "m_hGroundEntity") == -1 &&
		GetEntProp(client, Prop_Data, "m_nWaterLevel") == 0
	) {
		g_Players[client].taunt_movement_allowed = true;
		SetEntProp(client, Prop_Send, "m_bAllowMoveDuringTaunt", 1);
	}

	return MRES_Ignored;
}

// CTFGameMovement::TauntMove is the modern pass that owns taunt movement: for an
// ordinary taunt GetTauntMoveSpeed() is 0, so it overwrites the command's wish velocity
// (and the move speed it is clamped to) with nothing and the taunter cannot move at all.
// 2013 had no such pass, so bypass it and let the command's own move values through.
MRESReturn DetourCallback_CTFGameMovement_TauntMove(Address pThis, DHookReturn ret)
{
	int client = g_CurrentCommandClient;
	if (
		cvar_cancel_move.BoolValue &&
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
	if (!cvar_cancel_move.BoolValue || !g_Players[client].taunt_movement_allowed)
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

stock bool StrStartsWith(const char[] str, const char[] prefix)
{
	return strncmp(str, prefix, strlen(prefix)) == 0;
}
