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
