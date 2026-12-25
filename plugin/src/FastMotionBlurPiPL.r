// Fast Motion Blur: the PiPL resource. Every number here must equal what the
// code reports in PF_Cmd_GLOBAL_SETUP (checked by plugin/tools/check_bundle.sh).
#include "AEConfig.h"
#include "AE_EffectVers.h"
#include "FastMotionBlur.h"

#ifndef AE_OS_WIN
	#include <AE_General.r>
#endif

resource 'PiPL' (16000) {
	{
		Kind {
			AEEffect
		},
		Name {
			FMB_NAME
		},
		Category {
			FMB_CATEGORY
		},
		CodeMacARM64 {FMB_ENTRY_POINT},
		AE_PiPL_Version {
			2,
			0
		},
		AE_Effect_Spec_Version {
			PF_PLUG_IN_VERSION,
			PF_PLUG_IN_SUBVERS
		},
		AE_Effect_Version {
			FMB_VERSION_VALUE
		},
		AE_Effect_Info_Flags {
			0
		},
		AE_Effect_Global_OutFlags {
			FMB_OUT_FLAGS_VALUE
		},
		AE_Effect_Global_OutFlags_2 {
			FMB_OUT_FLAGS2_VALUE
		},
		AE_Effect_Match_Name {
			FMB_MATCH_NAME
		},
		AE_Reserved_Info {
			FMB_RESERVED_INFO_VALUE
		}
	}
};
