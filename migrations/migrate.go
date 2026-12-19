package migrations

import (
	"context"
	"crypto/sha256"
	"embed"
	"errors"
	"fmt"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/jackc/pgx/v5/stdlib"
	"github.com/pressly/goose/v3"
	"strings"
)

//go:embed *.sql
var sqlFiles embed.FS
var release = []struct{ file, artifact, schema string }{
	{"00001_baseline.sql", "5dc5e990151780e9287b16f16a5333cd7839feb66e9e5c11d547211a6f134299", "0b706b56ea579ae13e72c7ea4cc8595d9d972f4a15146ec80c9f90078ff08724"},
	{"00002_session_history.sql", "9524228c4ddc6739e22d25bf52a283feaffeb018fc4b66eccfe1c8f3ecd8a178", "b884eec7e2e93e7dee75af0c150d07e81f73e68541b60666bd0d5697999d119d"},
	{"00003_leases.sql", "49b1d8a90b0abdbf5379a24978457098617688f809401e01c895425ffbd3e3c2", "e6685b9548e9cd854839166cef0c11b127951d3ca53e5b82811056987670c100"},
	{"00004_effects.sql", "1b5d3a86ee044e306865a2298cde9b970d57a15d87fb3a0d6c53002294cdb547", "63305c081192aff847eb5d5e8fa593eb9cdf96083247d5da88701fac265f123f"},
	{"00005_dispatch.sql", "c9919135c80619cfa7c1104cea8f1ef590f76096b856f757a60d5ed6aa9c7bf6", "e4ac868b66d5cde1e983c5c25fd829a86b795bc982b549b1da9885b292255553"},
	{"00006_control.sql", "281f4c28a5dc5cc2c44ebd75fb1e526fb4256bb07677b66b75bbdd4855972652", "6b4b8421534d2900876bfbcab5bf129b7df5965e1db6aa574c0008e49b513cfa"},
	{"00007_recovery.sql", "f3ae9c43359bde072b105dba3c4f4b15584a0a9a7a5e91644e6fd8a87dc78954", "cb692580237786c576c55e5507332b80c6b156e8530cbd15048e4b95adc9159c"},
	{"00008_recovery_limits.sql", "69e5273f1d32e86f3b2d6260788d4ec6edf1f1ee1f7d3bdd7990842384769475", "519fd02bac2f4001f63cb1b662987d7a38734c257b1172b37cd1621972079deb"},
	{"00009_billing.sql", "e0821140ab65bd511a725fcc355712bc7776c1a4b88f63951feb237975af304e", "15feb0b22bc535aa6e7af8f507641cb60389b16b37b3b4306fa8e20d3029b9a7"},
	{"00010_identity.sql", "60a3ba9e6b4f975f40e26f419ebba0e547601fab2ea82998c8052964ee48cec5", "0fe86c5c7010d081a0458b8738b96e562a1afcfa7b970c6d46bb166a8ca7468e"},
	{"00011_product.sql", "8b10884bd2274e55d5d8b11bebfc26bd2720385091347609ace8d7e307fc1b63", "8d1acb0ca6f122497d28ea41031742f711cdcc70c19be6bca63fc41d37d16060"},
	{"00012_messages_visible_events.sql", "d3608c653df6e2a8f78caa30484c9ed5b831b85422838b6236fb0e9d5459ed40", "6e87d58f637be7e372f91458bd27c06dc6b4c2694345e6c4e0e6eb2501fe76be"},
	{"00013_public_frames.sql", "19a9e40a160e73fa505ec3fc40c77c8ffc028fe591c7eca7aa8a71989c39fcb6", "a737e62148ecd4c5ce72e93510778c70cbec69bd0a05060768f3eed2dbe3e9c7"},
	{"00014_web_chat.sql", "72c24a8b8b40b90ed944c0968ee4bd78a1c2ec500b50e74432263ca8724a9a60", "96b400159bd65fa82cbc72817667edf59e9fd6c9cf7f1a070e9517ca6904e4fa"},
	{"00015_bot_avatar.sql", "c632467ba6896053ae010cf0280d71688e806083fc0b2acab4d6e1f3c91d59f6", "754fda34827f43731bd6ef1375ad58f9f9a7365ee60204cb4fb42dd9893aa01c"},
	{"00016_composer_predictions.sql", "2793fd215d3ca582fb60722a9e3d6aa5ac57d04af448f7377db17a7bdc23bc39", "162eb6ca828929ebbf3146921f639c46327fd515a14612bc9c0c13aa7af87bce"},
	{"00017_tasks.sql", "cb7326ab6e92e9111ab46065ebee8cc1f2bc101734c91aec186d269cfc51301b", "34b631369da8a4f2e422d84bc0b4c475242209d7d5983d882f1ef89a8ea1b0ac"},
	{"00018_task_guard.sql", "08478da2af85bcfa9713dbca0961500b775fb4dbd95c090d9d2661bfd887287b", "5703c8f5ffefa5afa16570906def643fd52c72c4d8b3c0cad174974978e84a08"},
	{"00019_task_reentry.sql", "42dc5cb678e869954dcc0c712e41574c137ba4682e89e0584fd061bbc9f275f7", "f0837b856038f3765aa25053e1968504d16f4d3b23f869129b69572a79e9b82e"},
	{"00020_task_delivery.sql", "e648c3f956e57f436361f0c61f5cfb632caa6261abfcb01b601f1bb89933c68f", "1ef31c755c343b4fe1f2f872eb480e0a0f05908f71cb69f3832fb24724eef36a"},
	{"00021_approvals.sql", "6f0c8e5cf8fee563eee06e527dec25cc9a2bcde492e9f82e045565082b772c0e", "0a45df161dd8f5fd26d55271fb41b87a64ef8ce3f6e8bc1ea84c3088c1616192"},
	{"00022_permit_resume.sql", "a1f4d6675600a78a083b2e55f4e315456e3243a40b5f4f232f486861c26f9d78", "5b27ef48a2f3fabd8b7f6a6cd627333959214c7b3c9c9cb4489a85350f92f4cb"},
	{"00023_task_plan.sql", "dac65f1c73a2d0793f615f52072b89f44565442828f16f838c8a6284adc7df65", "5c2592638fad1152fcfb345384920fb46e756530f7d089ad12d16ecc91f8c7fd"},
	{"00024_task_events.sql", "7a88ba7d202f51f6af3a2da8713bc0fb79edcaeb34362db2e71031978d9aaa77", "ae6e1b5f4ad1fa149ff64cde193c0f283ac11607fabc8184844a3ad64fa8a80a"},
	{"00025_plan_guards.sql", "03406617be58891456483c10dfb04bc4bc1bdd75befb872b87e87fc46bc9ada3", "755f4378357967acae4d6e2e24d61c5a0266286273819deae389ef7de33a142c"},
	{"00026_context.sql", "1c14373c0b3ab409bca58c50fb8b77992b5bc6c73e4d958ed11c9e336993cd29", "0b0b6f8b5094c11151a556463497d313f72eee15f22b11a6b5ed9b5369e1b789"},
	{"00027_files.sql", "052a27b754a0d59488e364352faa3dff5453d02200b44c39db9cae2de96e19ed", "04bef5211fe09a66d59453a0559202990eb85469484cf93f466db78bfb7e61ba"},
	{"00028_file_access.sql", "21124f88c0a05a93fbcffd40a1b72cf16b5e7298cddb5a7ab5aebeb2f398865a", "62a3d0d93b1c392937a593a015961180fd23e664dc6ecf9f86dba0d1b04fad7e"},
	{"00029_share_fence.sql", "e970f3058a0323c17b555ac87fa4c63194359d29abbfb65ea06126cc761ea2df", "2f1343e57a73be188187c94d370cc7af6758a78aeedb0c374ebc8c75a414df14"},
	{"00030_history_range.sql", "2ba628cd9756b677b6241aa9474fde15018d7a0b21be718be33cb0a2ee64213f", "d00f31790ca1da5d746d7826f9841d45482bd059524a9ea49c3e5b5c713b8d87"},
	{"00031_task_stop.sql", "ec565838e0e485aa50b30652b99c3186f7aaeb02b7d7d53afb1fb87131aa010d", "49db510a8a6218b71273fe8fb9ba95fc969af6be4a7705e1449eeddec5d138f2"},
	{"00032_task_context.sql", "d7b4756b205a6e8f9651044ab4fbfa244869b6eb24a3326b03ba4d9819908aef", "db457198d67724fcfa11ea3b51e87af75bebfe332e27c6d15ef98ba75e1a310f"},
	{"00033_task_action.sql", "23a0aa5db3c313b29ba0dc7e10f0ebdd4cc55381155143e40641814e67e5552c", "e63e50d7a5b637272b7b90b97d437fa9756e37650c9707f1b0403efbd3902302"},
	{"00034_devices.sql", "eec71a770780ae5bb0ce3af08a686733629791d7cd901d305a71d0cd8f13feb1", "6464d66ed241435b43e22a5445f42843bf50273fbaf7aa455ef86775da8c0e4f"},
	{"00035_boxes.sql", "ea51b04842a995fe2626b0190a4024679e449b9a056987921957ca012acb96ae", "0188f89fa6cffce9a34448116b8b5f5adf7b45051409720a61dbb2b9aa6ffb2a"},
	{"00036_box_fences.sql", "2c5a85060cccdd40a79b767f42c110a88e7d94e383da18df5438a76ed0a8775a", "132d1621adb37c240187a9677ee76fef1ada9ea6e61128bc4431fa87f00066cd"},
	{"00037_box_files.sql", "fa636c8907b96030e7b01bbfb00102180b84ecbcf924ad2dca1fb7d667e6a5e2", "4fea68dcb47f1af4fd0ae5e4a942ee47b14ed5de148ceff8cd6c9d23a78b381d"},
	{"00038_box_workspace.sql", "eb8004dcf72c84fa8811c2260c7b0c1b91e6ad16d879c63337995337b1b2717e", "34a89d712efa4dd09c8c6f666ddd6b87be731f35b0961a6b216495927d66162e"},
	{"00039_office.sql", "73db571d473d6701e82deae9860359af727b1cf165b2be770c8ab2d9d6362611", "4aa1f75d0f94d46addd5cff3f6bd2e2a1363533b1d468ca08eabbe2a1b43de4f"},
	{"00040_bot_lifecycle.sql", "0ea7b2484d71129a1ad8a89e1a352c77ca0c3bb7f7052e86c575880e21ec7c68", "ab6e4ac067ee35d2b77f6619d84ac72db1c42023418533062741d1cf8f2192ba"},
	{"00041_bot_fences.sql", "762ce25ec3db9a4d82beb1d9f94f3c7d1c8dd9bc7433f434a30be722bf491090", "27f188f25b742eb8b20f65bc37d2d129f947d7b3c410b56aecfa1c305130b9a8"},
	{"00042_personal_groups.sql", "7588bdf78148787ad1902a3812edcc759211d8e37ecf7444436da4a9e084bbca", "cd171fe41befac1dbdc015efc9d2470b393820449ba01c390293b4c3b178834f"},
	{"00043_group_delivery.sql", "dd145b744c10ca7483baf1884a65fa041b4ae769919633f6dce8e275e431c1c0", "ef649d515f16e683fbf3e2a9cd782dc4cff3a0b5d4dfad089e4df79736068f6b"},
	{"00044_child_work.sql", "df00627cebe3849d6604625b524c22f75e6bbeb2448abd1199e44ef0156021ca", "bffa8c4ebd28a7e6fcdc4abdae360ef1a720d6071349f68b863d00c3e5558553"},
	{"00045_worker_gate_rls.sql", "d4af3b42c378014669245ee88676b2ee545cb69329ca61a8c5ca00679e19e852", "dfc2dbe06550f302efcc7a5396a279b5617eb082a5884beaae1c2ef37288f165"},
	{"00046_group_worker_context.sql", "dc7f87e506f6f73ba25557c90061743f764b4dc2a1d810593101c0ce67fe6998", "f99e88c269bbbf695ff7f4eac537de3c4ec45d780f5ce7bc2034a92141569d48"},
	{"00047_automation.sql", "1eccb2da7f045ded32059eee505ab2b3a9b032ec203640381a0882c79099c218", "5d7f80825e8f91436640907ffa54335a22e4bf97332e079d05cd711442e3bc94"},
	{"00048_child_reconciliation.sql", "1413b473acfde8b4af87c0783cc68d7d3bbd0a6f49b52d3f93a269b12f40cb06", "c3308f96eeb0310755ed2ad604519c1f006a81c9f850ee773bc064dfb43a44f2"},
	{"00049_work_parts.sql", "fc2fbcf8a0a8b6892ecd51c2c5bbe5eeb8ce972c94d1285da88345b01af6e00f", "f302b59f28c4a00fa47ff608c8fc6706b42bf6cca230a5c1fbb34c85b5693ad7"},
	{"00050_child_capacity_return.sql", "c0f71dd990006cf2c2b7ffd4ffcc53cf246bc53ddb62d7c5f259690ac862abdb", "d366dc59560ca7af063c74a245ea3202e10382c0b0f802cafcd47b23cd5e5ccc"},
	{"00051_child_delivery.sql", "71a7475180663284cee01c73a4e9d477160ff159b7b4d15ae75036d32d306573", "bc57531c254fbcedc6e9a1f1a66d522f98cd5b1fc47124cf4c81919b69783534"},
	{"00052_child_control.sql", "da937c7a0d70ad7605a8fafcd3ce9fd8165be6e42711c35c6db57d57d31b1397", "57082517b9307771eda43f1cf043e9f90781413f018e5b50b57f62e807fd5986"},
	{"00053_child_legacy_control.sql", "f5e4156e4a3c699fb00cfb089ea9a75e1858fdba0ce6ed3eb7c4f2f3b9adaee8", "8f41d8f11f9a12efc2ac5af7c26ceaf46404c55e64e4584c8eec35ce688f3943"},
	{"00054_bot_delegation.sql", "d9d00ec39d6f7c68e911b12b18353b239a118c5bb7e1fad137296c9a10ce8c42", "5a84dc9f979451403c0b34abaa8251f31d1b8a0d79700251713a1591582348c6"},
	{"00055_chat_text.sql", "0ff719ccffed7fd500e14b3ed26be81d99ca0fff5896ac062782cd0b884f2f3d", "5e3c89b46a46d845a7d977339f3c49d2506161ebd1302ee7a78b118ace25cae4"},
	{"00056_recipient_dm.sql", "47119dc0e98df44414ad7caf95f5c31164abdadcb5262164000b2b6ee37b3bdb", "7d8adf2dac7c7b9a10e3cb96c980265bc3b0e03334a9fbb87c7d2eb1c7f9c099"},
	{"00057_pricing_entitlements.sql", "244470024b5d29d89706c5475ad10b219205a8dfc2c6fecbd096756ede1c0282", "7140808c983140ee79306fe7f181e3b5cb95cb167e921b8c643efff748e84a42"},
	{"00058_pricing_fences.sql", "14d7282192f8de32cfa513e2d8df07557a75354b7c690f536ab33572c14dea59", "741124ec96907cfc934eb17b6395082796511e09b1d6966b6ffed145e0c1fd27"},
	{"00059_pricing_recheck.sql", "d5dc1b4d6fb7a457622010c28a47da0b489fa16e0f52b66fa6c323a8af9cbb1f", "b4f495ead2b938e16421cf0ef5b4df2458d60cfe34cb9edebe304fe20beea7ee"},
	{"00060_group_inbox.sql", "ee00799750a1a40180f9f0322e3be9fe226166382846702508c9b067c2bc1249", "1a262e226027ed0bdb1704fc6983301446f8b1618eaaee0b8feb2989b52476de"},
	{"00061_group_fences.sql", "568df19dd3bb107eb2a5cf20c142120a1e64c25f628aec7d33539f079bd55c98", "e5b21468bebf39be9e3babe12d5dcf42bc7be35bd31bf97c8d6dbc63143c4893"},
	{"00062_group_plan_and_routes.sql", "854e602110b563e7ee54f3567417cc05c4d7334c311fd6188fa6b454532ddb02", "40fc6f44af1c2b97f2eb96ba1055c7603c3635ef756402f51f3127066c3f1365"},
	{"00063_group_requests_and_delivery.sql", "e8c28210211c946d01a4bb2e932e8cd21d00eb22344e981211fab4ac1ce169be", "ab1045e30d2f0309a026983b6d1cba7bcc99cb3daaee84dda3f9997d0ef1ed33"},
	{"00064_message_reactions.sql", "60899857e31546296bad8b2bf22efb4e55f802402bf94eb9af66b06431fd7740", "4182edbd6d83a5f8cdb4cd7e63a769ef088e122365c95e29b26e3563e51a058c"},
	{"00065_personal_group_posts.sql", "0f3c182a6dfabbcf446ea97cfd27d925b01555a4317954ae4f318b2aa2c95935", "636ddc60c05171b2d00b31fb1019eba0f016ec19fdfd2ed508f77e3b8afd4dfb"},
	{"00066_english_model_instructions.sql", "1053ad913400f02cd5f775884cd800c846b95d32a9ffeb538bf1f3b21c8f535d", "2a554cd9cb8213ce0cbc34842027935018f7252198de05b991327ca4f7f01607"},
	{"00067_group_members.sql", "9a25edc2f65214b25a5a0e07d94d75766b68b039bb768be39cd01939099cde7c", "d9c95989ca2073fa1923a3cb2454a350f92b0598a097990f7af52de1db9226f2"},
	{"00068_private_group_members.sql", "70108ed1d254f27a14540f6e9ed33f373222387c4c901bd39e33d99998ddd183", "7fed92b05674ec5a3c6ea612f9414272653f4a5f2761c715dbde98b47356c3a0"},
	{"00069_private_member_context.sql", "b3a738341effa63c3c86bea4e5d4db0c949840ec7d9b95c72a1c8336c3b80eae", "f249b8cada75254f4b4ca938afd7d9ef0281ef9cccb2776bd02555dab78f3f40"},
	{"00070_group_followups_and_titles.sql", "11f7f0a180cb80fa4cb5085a47cd9028628594e45dee1fb57fb7172bb8d5500a", "ef9dcbcf7438286708319084bac18c59a412c68defaf077c8261f688d503bed4"},
	{"00071_group_task_prior.sql", "c29e1e259bd216fa46256f91d9489bbbe18c9ff21922bd52d46d4bd352a00bf8", "4feebdd69165ac0d6a84a600627228919927e6702157809d9d1d5c660ef65633"},
	{"00072_group_identity_and_management.sql", "5d1ecfbdf378e3b4df1b8482bf72144a196c795919fb320b17ce673756d97e3a", "c2a974c4dc0f8a2a7cc60cdce06bbcb7e0a065688c70703771c3034dda7ec577"},
	{"00073_skills.sql", "e6de26f14b3a36b414b9c37476493a75400e97c34bed933234bcfe65c468eb1f", "0d53fded411b0d4bafcb3c2c5c94827fc7d027ecbbfcf15d927bf3ab501a8246"},
	{"00074_skills.sql", "90b22a6b46d2c7745f26c705442d82a2e23de62ec6f8cae07b22f4805195ae84", "cdc746fb4dc89e2e90d026cbb0d3fc0b8ade14b2b7fc2095b5e3e20262d43550"},
	{"00075_identity_links.sql", "11e1dc3f07e791e63632300b1ca1d0cd0020f8de9c71d51e91077ff92e568994", "76e586067db6421ef992bebeb3f8156dd5698a48298c015657dae9df788a1275"},
	{"00076_shared_rooms.sql", "a415b65415ee39e7dfb65c8f492451f4551d27c07fe065219265373459f3010b", "53a0cf86b4ad52dd6551a02aafeb422a4f6e3834a1bed7564bd9da82ea7c5f8d"},
	{"00077_shared_history.sql", "f2acfa4288df53d705c9994f570296b89d767dfa4e86614dce8d398b3ee4b283", "78d9a84e563062e6c1778e4a3b40878ff7396c9f1e54ffaa2f90282793eaefe9"},
	{"00078_connections.sql", "26d117038e26e067123ccb953c99f70144d12f2f7b19702ec61b206a3a39495a", "c12eb8099877bb07c78ff07af9e17212785cba6b51bf192017326b2f65dce072"},
	{"00079_app_oauth.sql", "151ab1f206dd828b6320abddfec7152a0313fe13c2220cb35136661b5b75e61c", "19005e2dcbc1ca598f0ebf66405a96a392ce50ad6ae4f3d8d0ef347533f3a572"},
	{"00080_remote_wait.sql", "47f87368c08962ad35c4f22dd183d3a3b88dd7ea01c98120c580fd4d89713278", "054bd86f21f9f035a5df7d1ea62352547e09578b9c3c0817c07677264a736640"},
	{"00081_remote_resume.sql", "2a3a3d7379c79cd374ecbc8ad51ffaabe097c98f6711a63e95c24e673894426a", "856095c9453660c21509adba646c93a8331b84cd1a29e3211cc64975d9e26a0c"},
	{"00082_remote_consumer.sql", "bea0ee12d65e243f6418dd2968243b0bd33123d7301de2af2509463d435f44a1", "141a67cbf11d72d00acac370df79ef7ee0b8701aa626e649c7582dc4d7bc5961"},
	{"00083_outbound_drafts.sql", "20b993dff3403f2696c505633eb585f146dda672ce0ee10e1b91347a4cf38441", "416b605f4bf4732f02298ceb4f9e04570f3be0b8f5212c7c58304227c8d7f97d"},
	{"00084_remote_stop.sql", "865751f000eb0881686b90e65d00ef673c82515d53fd79aeff90c8e78fa07f2d", "4d1f6d772fe0de09fb4b308ac2fdba628aa5571c2804de329bde62cf4c78f945"},
	{"00085_remote_inputs.sql", "a6133568d3037bf05442a3df14258946a46e2a4b3c944329a3e890abe7c79cb3", "c697e1d9611cabe8a9ff7aecb0b698fd921918b1ebd6ad79cfb8a384edd369c0"},
	{"00086_remote_receipts.sql", "41b0b30d3deb0b49a7e237601f3c61ffb9d395556e779e7d2ab85d085999b94b", "3fa17d6ce7ed39bdde25e0703ea7f7e9af9f3cb16cddb84ad66537512ce2404d"},
	{"00087_remote_cancel.sql", "aac951b87e82029fa283a6b18d277f87308ed2e389c8ffcd9f2cf9130f158a0d", "190174e6f9b782b72ae9e60c95ef0b51e76de42d3057c95bb32c3c10e35b3f3b"},
	{"00088_skill_packages.sql", "671098ce82128c95dc2a14235cd95954d7f0a000b1486787e06157485de8657c", "2c06b022b3d5f88cc7a8d39f181f9cd6af796dfac64c3b0285c6b5f653ba2f02"},
	{"00089_box_scripts.sql", "09c7edcb3c8b59f55615c89291be9cf810efbb7e0910b3440daca21a4c08b5f8", "7c54f801a19293767c1568d4a3f623bb67614a3bc4732a5b633360603588fffa"},
	{"00090_script_scope.sql", "00ba723b0f4e89e2048547eecc9fa300e5b668978b49a5baa909d0525d484020", "7894408e262063469ce492b443e2b2a77dccf8a6f566940b1d87093810c533c3"},
	{"00091_box_stdio.sql", "bbd2af84578573e4f5553ca5bc9478f3e1293709e4b64e9b951a52f2cdd87893", "1f41aca1c6b08f3a4bf6ffd4f5a01677969901d7150f9ff9a92f0bc0225178df"},
	{"00092_box_pause.sql", "6f3c8b8848bb135ebbcb32fd113a3459065d1962a5f545bcea23992b3b5635df", "9a52b94a60c2eb9ed122d4b8348c987cd732639a76ead2d0ac873b483a407b92"},
	{"00093_box_checkpoints.sql", "a703c727276a334facd933fb673213b8a5679b0468cb2293354836de0905e846", "a23198f5d1956c4ca32a203ebe021e713bf66a58630523c7c4cbb1634cc386fe"},
	{"00094_box_waits.sql", "f7a58fca89c29d053ca3d569f1b8eea0d4f5de6a08ab50c0290d68bca6d01681", "7462251b5856d686fa60774c771e6ea12b85c8947e5384f2e3aa436c378a2d4e"},
	{"00095_source_fences.sql", "f6f0de608fbed72040c7d1bf74f17f7516144fbe60667772c6ccdb7972b328d3", "353d32f94985542992e0a6e8b7d0b3e4f78eaa18e2c0ab6c8d0ed2255c062178"},
	{"00096_desktop.sql", "fbc6be750b492648d4bf04285d4b7a67d2b9462cb795e00757c126fe8b11f625", "d79d83fe19dd3ec84773bcf807508ea59c6c0149e5998711abda2ee69b3eff7d"},
	{"00097_desktop_receipts.sql", "7b6a8f0ffa00ef74333cc51d524f0d623e804130ed24e0cdda8beebd3ec0e0c8", "a4da1aef77431efe0892c9c1a1c7e0bca1b764783b5967428cc4633b810cd214"},
	{"00098_handover.sql", "a2fae2c662334e0c237c70248230292f6e4b652fcc21b14b3fc5223bc2459fd4", "30078c2360a64b3f5c12b267cccd8302395b46c470b9652a02e073735c36babb"},
	{"00099_demonstrations.sql", "2355fcc6b50a39ebb807a26a368bca7d67b05dd299c7b95fad53b39248ea696e", "bc3e05f8e8bf495bbbb11537577bbe7d50dfdfd7a399eca4bc08460012afea1b"},
	{"00100_skydive.sql", "4f768772c7a5e20b6e82776d3cba598170fffc0b5c81123a79f8999d11515b60", "6b69ecae40e95282a21678984bb1983c6b13a683f9a95f6bd1522b653d79235e"},
	{"00101_desktop_limits.sql", "32368d83f3ccde5ee6f747225c1c039f087df87a8fb0cf35f086774a1e7506b3", "f1d31ab3c955663d4cb87122b6e0917249c0a9598e26a20bf2c3f3de52034172"},
	{"00102_sky_segments.sql", "fdfcd17722d628be793258ad7e0b5b50c74d00f219830ab808ce56043c92d7fe", "7f4dff768f2be58d3aa3c52a0a0e6be912e716cb208ab873d7684923ec2a8428"},
	{"00103_sky_origin.sql", "3e5f9e74c81164fd0608e9f3c9c123a988f0e731886b424cbf95b7a6347f1e67", "c4d836b1f3d5f8fddb28754783be6e8322080aa3b41a5bffd5d3a82cbc572ad6"},
	{"00104_sky_task_origin.sql", "ffca74d033b2e7994aa596bf6755e86387c45b9435a0545da510a9ae388533cb", "c3102a272325b4534dbf5412a340181c1e80eeb858cb8e9a9d975e68533a37d1"},
	{"00105_sky_attempt.sql", "022f96390d7f7e5ffd655e523c479e20db46587f7f2609fabfb86659d459f437", "f7f5c5421273b1195a5124883f47a799656f5486aa22c6bde1eb59068371dc38"},
	{"00106_sky_receipts.sql", "5bd7e0c89f5da507ef94c3ed634694bb498013bd23763bf55b7073b3d91f9c35", "cdd3e55c0d6c422fdc546679353c5d239c5cba718b0c93b4a87655b566683734"},
	{"00107_desktop_scope.sql", "961e0776aec1569559f8ab4d3f48ab3a36fd1b3393c6f3d722a604fa05ec2917", "bb52335ded106428bd3e7a7fefc11723cf5e53889cd4afba3385044fd78ad82e"},
	{"00108_desktop_wake.sql", "848c385cfbe6113cf38ccf8935d71ba973d319247e1c10d7501d6d75f7edc9a2", "b36978d3bac95e49583ce3166516b72192ddc4a2eb40b824350fc34aea50681c"},
	{"00109_sky_launch.sql", "7965ecd295d03391de1d5a91630754900b8c63a21d769f2b5b521aafefa19195", "b6c9cea21f704f835fa56bed4d1ad01e24397ba8ab374fa8ec1fb59ce3b82120"},
	{"00110_computer_work.sql", "b374753a634da97d3af005ea06d9961241dabfc5e50be7a9d660b1c6493f27df", "1ade08f0646bd48243e270522a7b708ed865047623e50c7866ad36b5446f78f1"},
	{"00111_skydive_batch.sql", "c5b44d13dfb66235ab9b4cdc0b4d70069543e5f7ac37d0552757bc85a53afc1c", "27733e21b25e9083f164bac23db3b890dfcf7d909323d533605f278a0fc4c2d1"},
}

// Stable catalog properties only. No data, installation-specific OIDs or statistics.
const fingerprint = `with objects as (
select nspname||'.'||relname name,c.* from pg_class c join pg_namespace n on n.oid=c.relnamespace where nspname in ('app','run','public')
), parts as (
select concat_ws('|',name,relkind,pg_get_userbyid(relowner),relrowsecurity,relforcerowsecurity,relacl) as v from objects
union all select concat_ws('|',o.name,a.attnum,a.attname,format_type(a.atttypid,a.atttypmod),a.attnotnull,a.attacl,pg_get_expr(d.adbin,d.adrelid)) from objects o join pg_attribute a on o.oid=a.attrelid left join pg_attrdef d on d.adrelid=o.oid and d.adnum=a.attnum where a.attnum>0 and not a.attisdropped
union all select o.name||conname||pg_get_constraintdef(c.oid) from pg_constraint c join objects o on o.oid=c.conrelid
union all select pg_get_indexdef(indexrelid) from pg_index join objects on objects.oid=indrelid
union all select pg_get_triggerdef(t.oid)||t.tgenabled::text from pg_trigger t join objects o on o.oid=t.tgrelid where not t.tgisinternal
union all select concat_ws('|',schemaname,tablename,policyname,permissive,roles,cmd,qual,with_check) from pg_policies where schemaname in ('app','run','public')
union all select concat_ws('|',nspname,pg_get_userbyid(proowner),proacl,pg_get_functiondef(p.oid)) from pg_proc p join pg_namespace n on n.oid=p.pronamespace where nspname in ('app','run','public')
union all select concat_ws('|',nspname,pg_get_userbyid(nspowner),nspacl) from pg_namespace where nspname in ('app','run','public')
) select encode(sha256(convert_to(string_agg(v,chr(10) order by v collate "C"),'UTF8')),'hex') from parts`

func check(ctx context.Context, c *pgx.Conn) error {
	var ledger, empty bool
	if err := c.QueryRow(ctx, `select to_regclass('public.goose_db_version') is not null,
 not exists(select from pg_namespace where left(nspname,3) <> 'pg_' and nspname not in ('information_schema','public'))
 and not exists(select from pg_class where relnamespace='public'::regnamespace)
 and not exists(select from pg_type where typnamespace='public'::regnamespace)
 and not exists(select from pg_proc where pronamespace='public'::regnamespace)
 and not exists(select from pg_extension where extname<>'plpgsql')`).Scan(&ledger, &empty); err != nil {
		return err
	}
	if !ledger {
		if empty {
			return nil
		}
		return errors.New("unknown_database")
	}
	var version int
	var valid bool
	if err := c.QueryRow(ctx, `select coalesce(max(version_id),0),coalesce(bool_and(is_applied and version_id=idx),false) from (select *,row_number() over(order by id)-1 idx from public.goose_db_version) t`).Scan(&version, &valid); err != nil {
		return err
	}
	if !valid || version <= 0 || version > len(release) {
		return errors.New("unsupported_database_version")
	}
	var actual string
	if err := c.QueryRow(ctx, fingerprint).Scan(&actual); err != nil {
		return err
	}
	if actual != release[version-1].schema {
		return fmt.Errorf("schema_drift %s", actual)
	}
	return nil
}
func Up(ctx context.Context, cfg *pgxpool.Config) (int, error) {
	entries, err := sqlFiles.ReadDir(".")
	if err != nil || len(entries) != len(release) {
		return 0, errors.New("migration_manifest")
	}
	for i, r := range release {
		b, e := sqlFiles.ReadFile(r.file)
		if e != nil || entries[i].Name() != r.file || fmt.Sprintf("%x", sha256.Sum256(b)) != r.artifact {
			return 0, errors.New("migration_digest")
		}
	}
	// Acquire before Goose may create its ledger. Each physical connection must
	// pass the same check, even if database/sql discards a broken connection.
	db := stdlib.OpenDB(*cfg.ConnConfig, stdlib.OptionAfterConnect(func(ctx context.Context, c *pgx.Conn) (failure error) {
		defer func() {
			if failure != nil {
				failure = errors.Join(failure, c.Close(context.Background()))
			}
		}()
		if e := cfg.AfterConnect(ctx, c); e != nil {
			return e
		}
		if _, e := c.Exec(ctx, "SET ROLE hisuda_owner; SELECT pg_advisory_lock(827419024)"); e != nil {
			return e
		}
		return check(ctx, c)
	}))
	db.SetMaxOpenConns(1)
	defer db.Close()
	p, e := goose.NewProvider(goose.DialectPostgres, db, sqlFiles)
	if e != nil {
		return 0, e
	}
	applied, e := p.Up(ctx)
	if e != nil {
		return 0, e
	}
	var actual string
	if e = db.QueryRowContext(ctx, fingerprint).Scan(&actual); e != nil {
		return 0, e
	}
	if actual != release[len(release)-1].schema {
		return 0, fmt.Errorf("schema_drift %s", actual)
	}
	return len(applied), nil
}

// Driver diagnostics can contain SQL and connection settings.
func Reason(err error) string {
	if s := err.Error(); strings.HasPrefix(s, "schema_drift ") && len(s) == 77 {
		return s
	}
	for _, s := range []string{"schema_drift", "unsupported_database_version", "unknown_database", "migration_manifest", "migration_digest", "database_identity_rejected"} {
		if strings.Contains(err.Error(), s) {
			return s
		}
	}
	var pg *pgconn.PgError
	if errors.As(err, &pg) {
		return "sqlstate=" + pg.Code
	}
	return "connection_or_migration_error"
}
