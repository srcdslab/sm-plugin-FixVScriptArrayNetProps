#pragma semicolon 1
#pragma newdecls required

#include <sourcemod>

#define PLUGIN_VERSION "1.0.2"

public Plugin myinfo =
{
	name = "FixVScriptArrayNetProps",
	author = "Rushaway",
	description = "Restores VScript NetProps access to array send props (m_hMyWeapons, m_iAmmo...) on CS:S 11345315+",
	version = PLUGIN_VERSION,
	url = "https://github.com/srcdslab/sm-plugin-FixVScriptArrayNetProps"
};

// SendPropType (public/dt_common.h)
#define DPT_Array          5
#define DPT_DataTable      6

// SendProp flags (public/dt_common.h)
#define SPROP_INSIDEARRAY  (1 << 8)

#define GAMEDATA_FILE      "FixVScriptArrayNetProps.games"

// Sanity limits (CS:S has ~300 server classes; MAX_ARRAY_ELEMENTS is 2048 in dt_common.h)
#define MAX_SERVER_CLASSES 4096
#define MAX_TABLE_PROPS    4096

// Layout of SendProp, SendTable and ServerClass (from the gamedata)
int g_iPointerSize; // 4 on linux (i386), 8 on linux64
int g_iSendPropSize;
int g_iSendPropType;
int g_iSendPropArrayProp;
int g_iSendPropVarName;
int g_iSendPropFlags;
int g_iSendPropProxyFn;
int g_iSendPropDataTableProxyFn;
int g_iSendPropDataTable;
int g_iSendPropExtraData;
int g_iSendTableProps;
int g_iSendTableNumProps;
int g_iSendTableNetTableName;
int g_iServerClassTable;
int g_iServerClassNext;

// The proxies installed by SendPropUtlVector, the only code that sets a real m_pExtraData
Address g_aProxyUtlVectorElement;
Address g_aProxyUtlVectorElementDataTable;
Address g_aProxyUtlVectorLength;
Address g_aProxyLengthTable;

Address g_aServerClassHead;

StringMap g_smVisitedTables;
int g_iTables;
int g_iProps;
int g_iCleared;
int g_iClearedTables;
int g_iKept;
int g_iUnexpected;

public void OnPluginStart()
{
	GameData gd = new GameData(GAMEDATA_FILE);
	if (gd == null)
		SetFailState("Could not load gamedata \"%s\"", GAMEDATA_FILE);

	g_iPointerSize               = GetOffsetOrFail(gd, "PointerSize");
	g_iSendPropSize              = GetOffsetOrFail(gd, "SendProp_Size");
	g_iSendPropType              = GetOffsetOrFail(gd, "SendProp_m_Type");
	g_iSendPropArrayProp         = GetOffsetOrFail(gd, "SendProp_m_pArrayProp");
	g_iSendPropVarName           = GetOffsetOrFail(gd, "SendProp_m_pVarName");
	g_iSendPropFlags             = GetOffsetOrFail(gd, "SendProp_m_Flags");
	g_iSendPropProxyFn           = GetOffsetOrFail(gd, "SendProp_m_ProxyFn");
	g_iSendPropDataTableProxyFn  = GetOffsetOrFail(gd, "SendProp_m_DataTableProxyFn");
	g_iSendPropDataTable         = GetOffsetOrFail(gd, "SendProp_m_pDataTable");
	g_iSendPropExtraData         = GetOffsetOrFail(gd, "SendProp_m_pExtraData");
	g_iSendTableProps            = GetOffsetOrFail(gd, "SendTable_m_pProps");
	g_iSendTableNumProps         = GetOffsetOrFail(gd, "SendTable_m_nProps");
	g_iSendTableNetTableName     = GetOffsetOrFail(gd, "SendTable_m_pNetTableName");
	g_iServerClassTable          = GetOffsetOrFail(gd, "ServerClass_m_pTable");
	g_iServerClassNext           = GetOffsetOrFail(gd, "ServerClass_m_pNext");

	if (g_iPointerSize != 4 && g_iPointerSize != 8)
	{
		delete gd;
		SetFailState("Invalid \"PointerSize\" %d in \"%s\" (expected 4 or 8)", g_iPointerSize, GAMEDATA_FILE);
	}

	g_aProxyUtlVectorElement          = GetMemSigOrFail(gd, "SendProxy_UtlVectorElement");
	g_aProxyUtlVectorElementDataTable = GetMemSigOrFail(gd, "SendProxy_UtlVectorElement_DataTable");
	g_aProxyUtlVectorLength           = GetMemSigOrFail(gd, "SendProxy_UtlVectorLength");
	g_aProxyLengthTable               = GetMemSigOrFail(gd, "SendProxy_LengthTable");

	Address aHead = gd.GetAddress("g_pServerClassHead");
	delete gd;

	if (aHead == Address_Null)
		SetFailState("Could not find g_pServerClassHead in \"%s\"", GAMEDATA_FILE);

	g_aServerClassHead = LoadAddressFromAddress(aHead);
	FixAllSendTables();
}

int GetOffsetOrFail(GameData gd, const char[] sKey)
{
	int iOffset = gd.GetOffset(sKey);
	if (iOffset == -1)
	{
		delete gd;
		SetFailState("Could not find offset \"%s\" in \"%s\" (only linux and linux64 are supported)", sKey, GAMEDATA_FILE);
	}
	return iOffset;
}

Address GetMemSigOrFail(GameData gd, const char[] sKey)
{
	Address aAddress = gd.GetMemSig(sKey);
	if (aAddress == Address_Null)
	{
		delete gd;
		SetFailState("Could not find signature \"%s\" in \"%s\" (only linux and linux64 are supported)", sKey, GAMEDATA_FILE);
	}
	return aAddress;
}

// Never assign to an Address (int64) parameter: spcomp 1.13.0.7427 stores the new value over the
// argument slot (which holds a pointer to the value) and the next read of the parameter throws
// "Invalid memory access" (seen on MAPS TEST 2026-12-16). Work on locals and globals only.
void FixAllSendTables()
{
	g_smVisitedTables = new StringMap();
	g_iTables = 0;
	g_iProps = 0;
	g_iCleared = 0;
	g_iClearedTables = 0;
	g_iKept = 0;
	g_iUnexpected = 0;

	int iClasses = 0;
	Address aServerClass = g_aServerClassHead;
	while (aServerClass != Address_Null && iClasses < MAX_SERVER_CLASSES)
	{
		iClasses++;
		Address aTable = LoadAddressFromAddress(aServerClass + view_as<Address>(g_iServerClassTable));
		WalkSendTable(aTable, false);

		Address aNext = LoadAddressFromAddress(aServerClass + view_as<Address>(g_iServerClassNext));
		aServerClass = aNext;
	}

	delete g_smVisitedTables;

	LogMessage("Scanned %d server classes, %d send tables, %d props: cleared a stale m_pExtraData on %d array props in %d tables, kept %d real ones (SendPropUtlVector), left %d unexpected ones untouched.",
		iClasses, g_iTables, g_iProps, g_iCleared, g_iClearedTables, g_iKept, g_iUnexpected);
}

// bArrayElements: the table is the element table of a SendPropArray3 (its parent DataTable prop has an m_pArrayProp).
void WalkSendTable(Address aTable, bool bArrayElements)
{
	if (aTable == Address_Null)
		return;

	// A table can be reached from many server classes (DT_BaseEntity...): handle it once.
	char sKey[16];
	IntToString(view_as<int>(aTable), sKey, sizeof(sKey));
	if (!g_smVisitedTables.SetValue(sKey, true, false))
		return;

	g_iTables++;

	Address aProps = LoadAddressFromAddress(aTable + view_as<Address>(g_iSendTableProps));
	int iNumProps = LoadFromAddress(aTable + view_as<Address>(g_iSendTableNumProps), NumberType_Int32);
	if (aProps == Address_Null || iNumProps <= 0)
		return;

	if (iNumProps > MAX_TABLE_PROPS)
	{
		char sTable[64];
		ReadCString(LoadAddressFromAddress(aTable + view_as<Address>(g_iSendTableNetTableName)), sTable, sizeof(sTable));
		LogError("Skipped table %s: %d props, not a valid send table (wrong gamedata?)", sTable, iNumProps);
		return;
	}

	int iCleared = 0;
	for (int i = 0; i < iNumProps; i++)
	{
		Address aProp = aProps + view_as<Address>(i * g_iSendPropSize);
		int iType = LoadFromAddress(aProp + view_as<Address>(g_iSendPropType), NumberType_Int32);
		g_iProps++;

		if (!IsNullPointerAt(aProp + view_as<Address>(g_iSendPropExtraData)))
		{
			if (IsUtlVectorProp(aProp, iType))
			{
				// Real CSendPropExtra_UtlVector, read by the SendProxy_UtlVector* proxies: keep it.
				g_iKept++;
			}
			else if (bArrayElements || iType == DPT_Array
				|| (LoadFromAddress(aProp + view_as<Address>(g_iSendPropFlags), NumberType_Int32) & SPROP_INSIDEARRAY))
			{
				// Stale stack value copied by SendPropArray3 / array templates: nothing reads it but NetProps.
				StoreToAddress(aProp + view_as<Address>(g_iSendPropExtraData), 0, NumberType_Int32, false);
				if (g_iPointerSize == 8)
					StoreToAddress(aProp + view_as<Address>(g_iSendPropExtraData + 4), 0, NumberType_Int32, false);
				iCleared++;
			}
			else
			{
				g_iUnexpected++;
				char sTable[64], sProp[64];
				ReadCString(LoadAddressFromAddress(aTable + view_as<Address>(g_iSendTableNetTableName)), sTable, sizeof(sTable));
				ReadCString(LoadAddressFromAddress(aProp + view_as<Address>(g_iSendPropVarName)), sProp, sizeof(sProp));
				LogMessage("Left untouched: %s.%s (type %d) has an m_pExtraData that is neither an array element nor SendPropUtlVector data.", sTable, sProp, iType);
			}
		}

		if (iType == DPT_DataTable)
		{
			Address aSubTable = LoadAddressFromAddress(aProp + view_as<Address>(g_iSendPropDataTable));
			// Only SendPropArray3 sets m_pArrayProp on a DataTable prop
			bool bSubIsArray = !IsNullPointerAt(aProp + view_as<Address>(g_iSendPropArrayProp));
			WalkSendTable(aSubTable, bSubIsArray);
		}
	}

	if (iCleared > 0)
	{
		g_iCleared += iCleared;
		g_iClearedTables++;

		char sTable[64];
		ReadCString(LoadAddressFromAddress(aTable + view_as<Address>(g_iSendTableNetTableName)), sTable, sizeof(sTable));
		LogMessage("Cleared %d/%d props in table %s", iCleared, iNumProps, sTable);
	}
}

// Props built by SendPropUtlVector: "lengthprop%d" (SendProxy_UtlVectorLength), "lengthproxy"
// (SendProxy_LengthTable) and the elements (SendProxy_UtlVectorElement[_DataTable]).
bool IsUtlVectorProp(Address aProp, int iType)
{
	if (iType == DPT_DataTable)
	{
		Address aProxy = LoadAddressFromAddress(aProp + view_as<Address>(g_iSendPropDataTableProxyFn));
		return aProxy == g_aProxyUtlVectorElementDataTable || aProxy == g_aProxyLengthTable;
	}

	Address aProxy = LoadAddressFromAddress(aProp + view_as<Address>(g_iSendPropProxyFn));
	return aProxy == g_aProxyUtlVectorElement || aProxy == g_aProxyUtlVectorLength;
}

// Tests a pointer-sized field (4 or 8 bytes) without turning its value into an Address.
bool IsNullPointerAt(Address aField)
{
	if (g_iPointerSize == 4)
		return LoadFromAddress(aField, NumberType_Int32) == 0;

	return LoadFromAddress(aField, NumberType_Int32) == 0
		&& LoadFromAddress(aField + view_as<Address>(4), NumberType_Int32) == 0;
}

void ReadCString(Address aString, char[] sBuffer, int iMaxLen)
{
	sBuffer[0] = '\0';
	if (aString == Address_Null)
		return;

	for (int i = 0; i < iMaxLen - 1; i++)
	{
		int c = LoadFromAddress(aString + view_as<Address>(i), NumberType_Int8);
		sBuffer[i] = c;
		if (c == 0)
			return;
	}
	sBuffer[iMaxLen - 1] = '\0';
}
