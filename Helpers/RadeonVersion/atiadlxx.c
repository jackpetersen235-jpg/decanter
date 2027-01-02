/* A stand-in for AMD's driver library, for Red Dead Redemption 2 under Wine.
 *
 * D3DMetal reports the Mac's GPU as an AMD card, so the game asks AMD's driver for its version
 * (amd_ags_x64.dll -> atiadlxx.dll). There is no AMD driver, and the game then stops on a warning
 * that Wine never shows. This answers the version question and reports no adapters, so nothing
 * else about the game changes. */
#include <string.h>

#define ADL_OK 0
#define EXPORT __declspec(dllexport)
#define MAX_PATH_ADL 256

typedef struct { char driver[MAX_PATH_ADL], catalyst[MAX_PATH_ADL], webLink[MAX_PATH_ADL]; } Versions;
typedef struct { char driver[MAX_PATH_ADL], catalyst[MAX_PATH_ADL], crimson[MAX_PATH_ADL],
                 webLink[MAX_PATH_ADL]; } VersionsX2;

static const char DRIVER[] = "32.0.12033.1030";
static const char SOFTWARE[] = "24.12.1";

EXPORT int ADL2_Main_Control_Create(void *allocate, int connectedOnly, void **context) {
    static int token;
    if (context) *context = &token;
    return ADL_OK;
}
EXPORT int ADL2_Main_Control_Destroy(void *context) { return ADL_OK; }
EXPORT int ADL2_Adapter_NumberOfAdapters_Get(void *context, int *count) {
    if (count) *count = 0;
    return ADL_OK;
}
EXPORT int ADL2_Graphics_Versions_Get(void *context, Versions *v) {
    if (!v) return -1;
    memset(v, 0, sizeof *v);
    strcpy(v->driver, DRIVER); strcpy(v->catalyst, SOFTWARE);
    return ADL_OK;
}
EXPORT int ADL2_Graphics_VersionsX2_Get(void *context, VersionsX2 *v) {
    if (!v) return -1;
    memset(v, 0, sizeof *v);
    strcpy(v->driver, DRIVER); strcpy(v->catalyst, SOFTWARE); strcpy(v->crimson, SOFTWARE);
    return ADL_OK;
}

/* amd_ags_x64.dll refuses the library unless all of these exist. None is reached without an adapter. */
#define ADL_ERR_NOT_SUPPORTED (-8)
#define UNSUPPORTED(name) EXPORT int name(void) { return ADL_ERR_NOT_SUPPORTED; }
UNSUPPORTED(ADL2_Adapter_AdapterInfoX2_Get)
UNSUPPORTED(ADL2_Adapter_Graphic_Core_Info_Get)
UNSUPPORTED(ADL2_Adapter_MemoryInfo_Get)
UNSUPPORTED(ADL2_Display_DDCInfo2_Get)
UNSUPPORTED(ADL2_Display_DisplayInfo_Get)
UNSUPPORTED(ADL2_Display_DisplayMapConfig_Get)
UNSUPPORTED(ADL2_Display_FreeSync_Cap)
UNSUPPORTED(ADL2_Display_Modes_Get)
UNSUPPORTED(ADL2_Display_SLSMapConfig_Get)
UNSUPPORTED(ADL2_Display_SLSMapIndex_Get)
UNSUPPORTED(ADL2_Display_SourceContentAttribute_Get)
UNSUPPORTED(ADL2_Display_SourceContentAttribute_Set)
UNSUPPORTED(ADL2_GcnAsicInfo_Get)
UNSUPPORTED(ADL2_Overdrive6_Capabilities_Get)
UNSUPPORTED(ADL2_Overdrive6_StateInfo_Get)
UNSUPPORTED(ADL2_Overdrive8_Init_Setting_Get)
UNSUPPORTED(ADL2_OverdriveN_CapabilitiesX2_Get)
UNSUPPORTED(ADL2_OverdriveN_Capabilities_Get)
UNSUPPORTED(ADL2_OverdriveN_MemoryClocksX2_Get)
UNSUPPORTED(ADL2_OverdriveN_MemoryClocks_Get)
UNSUPPORTED(ADL2_OverdriveN_PowerLimit_Get)
UNSUPPORTED(ADL2_OverdriveN_SystemClocksX2_Get)
UNSUPPORTED(ADL2_OverdriveN_SystemClocks_Get)
UNSUPPORTED(ADL2_Overdrive_Caps)
