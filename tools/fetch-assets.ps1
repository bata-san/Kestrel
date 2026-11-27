# Fetch the reference glTF scenes from KhronosGroup/glTF-Sample-Assets.
#
# Every file is downloaded from a pinned commit and checked against a SHA-256
# recorded here. Files land in assets/external/ (git-ignored, never committed).
# Licenses: see assets/README.md.
#
# Usage:
#   pwsh tools/fetch-assets.ps1                      # license-clear assets only
#   pwsh tools/fetch-assets.ps1 -IncludeRestricted   # also Sponza and DamagedHelmet
#
# Sponza (CRYENGINE Limited License Agreement) and DamagedHelmet (derived from a
# CC-BY-NC-4.0 model) are not fetched by default. Read assets/README.md before
# passing -IncludeRestricted.
[CmdletBinding()]
param(
    [switch]$IncludeRestricted,
    [string]$Destination = (Join-Path (Split-Path -Parent $PSScriptRoot) 'assets/external')
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$Commit = 'e124e8d8d7330a5372bc2b4d00d39a4a9d7997ea'
$BaseUrl = "https://raw.githubusercontent.com/KhronosGroup/glTF-Sample-Assets/$Commit/Models"
$Restricted = @('Sponza', 'DamagedHelmet')

# Model -> files (path under Models/, SHA-256).
$Assets = [ordered]@{
    'BoxTextured' = @(
        @{ Path = 'BoxTextured/LICENSE.md'; Sha256 = '2dc0e20b0847f06c8156878facbd3521ca6876451a6a807cc398545d9d0a83dd' }
        @{ Path = 'BoxTextured/glTF-Binary/BoxTextured.glb'; Sha256 = 'b510eca2e2ef33f62f9ed57d6e7ce2d10ebb2bdebc4a8e59d347719ba81abdf4' }
        @{ Path = 'BoxTextured/glTF/BoxTextured.gltf'; Sha256 = '1e9003a4a2a8822ff60da529357bd8e4dec4a59b1a479017993e7e2ad5fcebef' }
        @{ Path = 'BoxTextured/glTF/BoxTextured0.bin'; Sha256 = '2e8c0483fa6665c686ec345f89dcbb2a694a587442584d09f8a83a59633327bc' }
        @{ Path = 'BoxTextured/glTF/CesiumLogoFlat.png'; Sha256 = '9c22b05c5b136d03c5621a8765e50a8322be6c35b9de53e9fe22685840d7f469' }
    )
    'DamagedHelmet' = @(
        @{ Path = 'DamagedHelmet/LICENSE.md'; Sha256 = '9ee9b071d55c4529173af454db46811b631de2f37182e58106e21865366cf865' }
        @{ Path = 'DamagedHelmet/glTF-Binary/DamagedHelmet.glb'; Sha256 = 'a1e3b04de97b11de564ce6e53b95f02954a297f0008183ac63a4f5974f6b32d8' }
    )
    'FlightHelmet' = @(
        @{ Path = 'FlightHelmet/LICENSE.md'; Sha256 = 'dae9c3cacb2b7ea8289b3f32f2d38560d39070d3848288aa1f6f94140023f7ba' }
        @{ Path = 'FlightHelmet/glTF/FlightHelmet.bin'; Sha256 = '9e623a27f837e1cc995d1380da5fd3becf4d29586fefba882fc0ba76b49f94bf' }
        @{ Path = 'FlightHelmet/glTF/FlightHelmet.gltf'; Sha256 = 'c9c16c8b85749f62f38ec6069700e5388c6894d8e566f51a35cc270255402cd3' }
        @{ Path = 'FlightHelmet/glTF/FlightHelmet_Materials_GlassPlasticMat_BaseColor.png'; Sha256 = '0914544aabe161046f417274051e34ecc85163cfce6698581b3e1e18c96fe4f1' }
        @{ Path = 'FlightHelmet/glTF/FlightHelmet_Materials_GlassPlasticMat_Normal.png'; Sha256 = 'c297f18f3b4259fc8b411cdc843a4a44b8cef3e3a53b21cec7b53574e5ef6872' }
        @{ Path = 'FlightHelmet/glTF/FlightHelmet_Materials_GlassPlasticMat_OcclusionRoughMetal.png'; Sha256 = 'd4519704f15395c7138421a5814b478df549a2411bc6fa97dd6d02ba62dc6c54' }
        @{ Path = 'FlightHelmet/glTF/FlightHelmet_Materials_LeatherPartsMat_BaseColor.png'; Sha256 = 'c9346ac6daa3ad34d0b36c1e7cf311ccbcc298710ea453cdf3b6ad40dc60013f' }
        @{ Path = 'FlightHelmet/glTF/FlightHelmet_Materials_LeatherPartsMat_Normal.png'; Sha256 = '7fb69b26f80c67df41e87d7344bde9d24dda0be77546b0a6acabc4040694872a' }
        @{ Path = 'FlightHelmet/glTF/FlightHelmet_Materials_LeatherPartsMat_OcclusionRoughMetal.png'; Sha256 = 'b77e60f175e4632cd3d892bc9f0e748f522c9288a469585d5cb90270cd68910e' }
        @{ Path = 'FlightHelmet/glTF/FlightHelmet_Materials_LensesMat_BaseColor.png'; Sha256 = 'b55f6561f8adabc907360443aab010f3effaf05074fdccea46d8c2d66247cf16' }
        @{ Path = 'FlightHelmet/glTF/FlightHelmet_Materials_LensesMat_Normal.png'; Sha256 = '430775894001933044c89070b1bfd4f9b8489f74780b1ab7079efb0afca95d8d' }
        @{ Path = 'FlightHelmet/glTF/FlightHelmet_Materials_LensesMat_OcclusionRoughMetal.png'; Sha256 = '35d81a71ab184f9b50f63ff8f3e0f90cfb6c99f9b2d9ed9d9887a902c16a458d' }
        @{ Path = 'FlightHelmet/glTF/FlightHelmet_Materials_MetalPartsMat_BaseColor.png'; Sha256 = '8e26add3ad1b2398d58638580bb1fe56f2fbae3572b4a682b6595a5a26fb1b40' }
        @{ Path = 'FlightHelmet/glTF/FlightHelmet_Materials_MetalPartsMat_Normal.png'; Sha256 = 'a833fcc12718c02bcba97cbc9760d06c4a711ce7f36c23076e7cf6d4393a80e7' }
        @{ Path = 'FlightHelmet/glTF/FlightHelmet_Materials_MetalPartsMat_OcclusionRoughMetal.png'; Sha256 = '17f3e27b51011b8f98751dae25958e2b850fcf1467f1019bec812553e0e5eb1d' }
        @{ Path = 'FlightHelmet/glTF/FlightHelmet_Materials_RubberWoodMat_BaseColor.png'; Sha256 = 'f751d643d1f220b300705d9ad57ed284a883eb7d3788469199b752f4381dcc37' }
        @{ Path = 'FlightHelmet/glTF/FlightHelmet_Materials_RubberWoodMat_Normal.png'; Sha256 = 'bb70753c836c59db7e245e5fe2c9db8eee833d29d67e03da348f6adb1e95142a' }
        @{ Path = 'FlightHelmet/glTF/FlightHelmet_Materials_RubberWoodMat_OcclusionRoughMetal.png'; Sha256 = '2727d4638514f75fcbd29777bf03db6bd2f0f1ad926e2976cf2346aa22c0bd19' }
    )
    'MetalRoughSpheres' = @(
        @{ Path = 'MetalRoughSpheres/LICENSE.md'; Sha256 = '3fb5f670bda1b4a02382c61a92cfd3f85ff744dffa3cd203ec0fc734ab8623fc' }
        @{ Path = 'MetalRoughSpheres/glTF/MetalRoughSpheres.gltf'; Sha256 = 'a24fd6fd24b2baef80a5d56b465a55635f7ec79039414e25c341d1402cc28048' }
        @{ Path = 'MetalRoughSpheres/glTF/MetalRoughSpheres0.bin'; Sha256 = 'f35a1caf37837b2987e24859d812a23e40ca37e1f741782e2a754961250e8c36' }
        @{ Path = 'MetalRoughSpheres/glTF/Spheres_BaseColor.png'; Sha256 = '7327b8de2ce91d0ca4fdefcf28fdc58cb555e885a8e5f3b3cfab867c3f349efc' }
        @{ Path = 'MetalRoughSpheres/glTF/Spheres_MetalRough.png'; Sha256 = '7b352787106705789df0e025a8ea2209074569cd87029369bc66080dfca78e5a' }
    )
    'Sponza' = @(
        @{ Path = 'Sponza/LICENSE.md'; Sha256 = '5e81ddd42dc33f3f9c1c7733f6a606342e7103350dd6be9671f6947721e3496d' }
        @{ Path = 'Sponza/glTF/10381718147657362067.jpg'; Sha256 = 'c119be5aae2419a8120fd17691033ca28e0b5546cef7e31d40f6dec1543affee' }
        @{ Path = 'Sponza/glTF/10388182081421875623.jpg'; Sha256 = 'c915c9cc8be8f198ab1cc3bc68c2f6c694b88432f381a8f27935d480141ae8f5' }
        @{ Path = 'Sponza/glTF/11474523244911310074.jpg'; Sha256 = '23c32277c33d8eac091cd73daf81561ebe3640eede49b037546ed5c244a01347' }
        @{ Path = 'Sponza/glTF/11490520546946913238.jpg'; Sha256 = '98e4c4a091fea684cd693f3ae7ebe83e491969b501b4cd6e1fdd6a3cc1fa5cab' }
        @{ Path = 'Sponza/glTF/11872827283454512094.jpg'; Sha256 = 'da2a0b308b4d6d57ffbcf4bb7509d4afe91156d5d86d0396e83d7cac883a4857' }
        @{ Path = 'Sponza/glTF/11968150294050148237.jpg'; Sha256 = 'bee42826d56d3ff719c4908c11ef65584fbe19e08273862fde7ec1408e44ba25' }
        @{ Path = 'Sponza/glTF/1219024358953944284.jpg'; Sha256 = '9cbd61fcb8047f1c21450eff05207b29d71824edd75483267b5fbc2f7b21378c' }
        @{ Path = 'Sponza/glTF/12501374198249454378.jpg'; Sha256 = 'fe640b8875c8ff04f4ec427274d2e799b703cff384b9c2dafef63b61d05f34fa' }
        @{ Path = 'Sponza/glTF/13196865903111448057.jpg'; Sha256 = '8c26ae9523cfae7a062fd074f74e0ddbb61630772f9a2130489e1d6e4724c38b' }
        @{ Path = 'Sponza/glTF/13824894030729245199.jpg'; Sha256 = '9158388312a76ba25a40d3b57978e1ace224882e53198a766494d98f9118aeba' }
        @{ Path = 'Sponza/glTF/13982482287905699490.jpg'; Sha256 = 'b91209e6ede0b905565bd719d6e27533abc7a5930d031a454f9aae65771fc4b0' }
        @{ Path = 'Sponza/glTF/14118779221266351425.jpg'; Sha256 = '994ba4e063564d75350ceec1381347a620baef75f9ca689e28718a88c3e3bd88' }
        @{ Path = 'Sponza/glTF/14170708867020035030.jpg'; Sha256 = '55cbda42c13377a71cb8ee78406309e888f56bc85af9473ca84a6097f2252166' }
        @{ Path = 'Sponza/glTF/14267839433702832875.jpg'; Sha256 = 'd14f693c5cf7d1e506865488fdb68daadd42bbdcb0c534e2f96ccfd747e46a60' }
        @{ Path = 'Sponza/glTF/14650633544276105767.jpg'; Sha256 = 'e8b68080eb4c5709536dfb7858d595d51d4bb725003e11b0f383acf76a7e05a3' }
        @{ Path = 'Sponza/glTF/15295713303328085182.jpg'; Sha256 = '5bbd0cbf2da7416d5620514ebb0c4837b0ccc841b649cf4070281aa333ff8520' }
        @{ Path = 'Sponza/glTF/15722799267630235092.jpg'; Sha256 = '8511ada3c77ed171a21d58362d996b20cfa6c632fe4c95c3a8614e410e623a31' }
        @{ Path = 'Sponza/glTF/16275776544635328252.png'; Sha256 = 'd6df943a0dcf535d9dfb009c2833e0c7dc21939cfe3a2c10316c552b3dc3441b' }
        @{ Path = 'Sponza/glTF/16299174074766089871.jpg'; Sha256 = '21d5f7ab6a7d05200b76165771fb3c5f14d006236a9dd27fff9eb92b69de4fa6' }
        @{ Path = 'Sponza/glTF/16885566240357350108.jpg'; Sha256 = '5562f0e76ca213d72295e48b8a14a59ee1971f58a47f95e5c022a4e78371c5aa' }
        @{ Path = 'Sponza/glTF/17556969131407844942.jpg'; Sha256 = 'cb09708202859d08764601acc9c9ea3b5254b2c4fd39dcc6b6055768c77aee9b' }
        @{ Path = 'Sponza/glTF/17876391417123941155.jpg'; Sha256 = '005b774a968c1f6af00e4bf97afd668a6a045126a94f524df722ba19edc77d61' }
        @{ Path = 'Sponza/glTF/2051777328469649772.jpg'; Sha256 = '0f25b73991003300bd5e2c8fcbc46ec4e2788a8deb42321f575d5187aee21b85' }
        @{ Path = 'Sponza/glTF/2185409758123873465.jpg'; Sha256 = '88861c8c7f10517c1d7942f316aae3b74dc5b8ae2faa2021d9dfe9d2c09fb24f' }
        @{ Path = 'Sponza/glTF/2299742237651021498.jpg'; Sha256 = 'da92fd0303571290c36b0f655f357fda77015b788613c65b18346480e1bd8324' }
        @{ Path = 'Sponza/glTF/2374361008830720677.jpg'; Sha256 = '782c48410db52360083719a48f8d15d29aa5cd4beeb817f1fd195083b2feb60a' }
        @{ Path = 'Sponza/glTF/2411100444841994089.jpg'; Sha256 = '12e1f2ea3c2714a6ec455fa8e623a702e33ef95765ebd09f7874a68fa55fd104' }
        @{ Path = 'Sponza/glTF/2775690330959970771.jpg'; Sha256 = '751606c94a5fe5bda3bf6709e7f6a74363bd7902bf2353d54e55ef3b50007487' }
        @{ Path = 'Sponza/glTF/2969916736137545357.jpg'; Sha256 = 'dfa17f2dee2cd2d850585673d19d5cda477a63e21659b346d8730e80edd3b347' }
        @{ Path = 'Sponza/glTF/332936164838540657.jpg'; Sha256 = '782c48410db52360083719a48f8d15d29aa5cd4beeb817f1fd195083b2feb60a' }
        @{ Path = 'Sponza/glTF/3371964815757888145.jpg'; Sha256 = 'd939d2e8bf11c2cf375154129f861b982c786b83db79cb9fde1a2b94b46caf62' }
        @{ Path = 'Sponza/glTF/3455394979645218238.jpg'; Sha256 = '967005ccfbf4d38f674df41aebb3e58ac1fdcd91f554ead7acfcc132372f8ec6' }
        @{ Path = 'Sponza/glTF/3628158980083700836.jpg'; Sha256 = '5a05dc004bbff7e6f89cffab57ae4f4fe2cf04dfbd22b52ec85cf17bf92c8855' }
        @{ Path = 'Sponza/glTF/3827035219084910048.jpg'; Sha256 = '1c2fc5ddaefc59763823f58d0450c00d114d89ab3d0ac395fd1316b664a8a56d' }
        @{ Path = 'Sponza/glTF/4477655471536070370.jpg'; Sha256 = 'f0592537da8edc8476d9903f4ab1839d1a7ab0efa2507d303e8720b57bedf848' }
        @{ Path = 'Sponza/glTF/4601176305987539675.jpg'; Sha256 = '70eaa9efca842696271d2e4e04b1c77c087f8b5350d8d90940b800cc654b269a' }
        @{ Path = 'Sponza/glTF/466164707995436622.jpg'; Sha256 = '21bb124f5b5d4d5e9c8d9773cd31dedfc41b30eb302af36e7257cf930152908e' }
        @{ Path = 'Sponza/glTF/4675343432951571524.jpg'; Sha256 = '9d5fd79619a52db0232edb2287f5f05c0124c304355e3b035a4e48c0871090bf' }
        @{ Path = 'Sponza/glTF/4871783166746854860.jpg'; Sha256 = '259b6659cb2681e06ef04becd49298d379f2f25b2cc468acf0c2ade4d190637c' }
        @{ Path = 'Sponza/glTF/4910669866631290573.jpg'; Sha256 = '70eaa9efca842696271d2e4e04b1c77c087f8b5350d8d90940b800cc654b269a' }
        @{ Path = 'Sponza/glTF/4975155472559461469.jpg'; Sha256 = 'fbdb7bcced57a005b84b4c3bbf744bae6309804cca51dabd9237e03a72fbc505' }
        @{ Path = 'Sponza/glTF/5061699253647017043.png'; Sha256 = '6fbdbf67d3501831ad3a4e2adbf3d27e4c3d13ba1d655e5861c3f39b5f899f65' }
        @{ Path = 'Sponza/glTF/5792855332885324923.jpg'; Sha256 = '9330cf1d51c8f6924b6c9ce09f2dedb21a82e1c7406c37d49ce95beca40bb3be' }
        @{ Path = 'Sponza/glTF/5823059166183034438.jpg'; Sha256 = '34b464edddbd2295b0ee23fa7a7a440a19456888c586acdc47032f841b302abd' }
        @{ Path = 'Sponza/glTF/6047387724914829168.jpg'; Sha256 = 'c39c9f304c2605be791b4c0a58cd0f8eb20de2dd6a4a4af893c4eb112d158353' }
        @{ Path = 'Sponza/glTF/6151467286084645207.jpg'; Sha256 = '170f6c637ebd71a101244eb4d80c3dcf7063caf89e42053d3114d8aeca755cdf' }
        @{ Path = 'Sponza/glTF/6593109234861095314.jpg'; Sha256 = '70eaa9efca842696271d2e4e04b1c77c087f8b5350d8d90940b800cc654b269a' }
        @{ Path = 'Sponza/glTF/6667038893015345571.jpg'; Sha256 = '34f6408c6b8e8dc3c89d528e014ee3b254c7208c41339cfd15c4ae5151ad7cbe' }
        @{ Path = 'Sponza/glTF/6772804448157695701.jpg'; Sha256 = '1ea4f9bc86354d363ea8153df9b7593c3bd3da153c53b9624c1fd8a960cb3ebc' }
        @{ Path = 'Sponza/glTF/7056944414013900257.jpg'; Sha256 = '782c48410db52360083719a48f8d15d29aa5cd4beeb817f1fd195083b2feb60a' }
        @{ Path = 'Sponza/glTF/715093869573992647.jpg'; Sha256 = 'd81efcb42b3a044595ca984cb46d941b159064bddae9a43ed8d9582db68d6b47' }
        @{ Path = 'Sponza/glTF/7268504077753552595.jpg'; Sha256 = '430758549ba2189d94f06abeaae092bfc0a1d8c22afc56f5caf3f99c5ee7407c' }
        @{ Path = 'Sponza/glTF/7441062115984513793.jpg'; Sha256 = '9edc7c1c73661658cd8ed7733728002d45fecd17cb37a962fb654ff1d8c1933d' }
        @{ Path = 'Sponza/glTF/755318871556304029.jpg'; Sha256 = '9f849f0510ca0df66ba1cba2380a6a1b481444d9e64b68da6b2ce202b54d9cec' }
        @{ Path = 'Sponza/glTF/759203620573749278.jpg'; Sha256 = 'c76e66915ce3abaf2ce365b314cf1e1a95f77bd4791adebdad01ab5c93658d0a' }
        @{ Path = 'Sponza/glTF/7645212358685992005.jpg'; Sha256 = 'da33886bb34e236f0ed9616ff40e87d87c4ab5ed458858e0d96839fa717978af' }
        @{ Path = 'Sponza/glTF/7815564343179553343.jpg'; Sha256 = '8ad0e8a9ca6de602225a527361bc718881de8741bc48927e27259a8803e7fed7' }
        @{ Path = 'Sponza/glTF/8006627369776289000.png'; Sha256 = '75328d1aac87f8539be2456e6a5392cef7c6d08476d75585eafcd334dbeee0c5' }
        @{ Path = 'Sponza/glTF/8051790464816141987.jpg'; Sha256 = '4f06c93f8e9f90be44a2e78847e57acec82bd793f58f7be7f86b088150730b88' }
        @{ Path = 'Sponza/glTF/8114461559286000061.jpg'; Sha256 = '06c6480e207ce64f9e7c08df3f7f21638da7da43f77682657f4c823acd8c81a5' }
        @{ Path = 'Sponza/glTF/8481240838833932244.jpg'; Sha256 = '1da7664b7b88ae58386a6e6b5eca2829537818061d704f002356d8fc483c1a28' }
        @{ Path = 'Sponza/glTF/8503262930880235456.jpg'; Sha256 = 'c288a37ed8373d1132644873624b096a72ba81d03cda601e050a5de24ba13c39' }
        @{ Path = 'Sponza/glTF/8747919177698443163.jpg'; Sha256 = '8e90e94cadf80528a3df3496035d3c77900eba24d88b1c1d31c9dce77990fc44' }
        @{ Path = 'Sponza/glTF/8750083169368950601.jpg'; Sha256 = '73a94a12fb0a9ab4c75e40996c9a2d49ac45ac18a8c8ae81d5ceb1c8ae52d6dc' }
        @{ Path = 'Sponza/glTF/8773302468495022225.jpg'; Sha256 = 'dc5bf5f3091b548f1dfe40410b1aa1e2e55d82e2d77ba57dbd1f92955a0d8ff8' }
        @{ Path = 'Sponza/glTF/8783994986360286082.jpg'; Sha256 = '93d495e33d754c5723c910e322ac94108fc753b65af082a19be5252905aa741b' }
        @{ Path = 'Sponza/glTF/9288698199695299068.jpg'; Sha256 = '7f55814430f289e89c7d675c3db925eee904fbc566ff83f4b49904de53138e98' }
        @{ Path = 'Sponza/glTF/9916269861720640319.jpg'; Sha256 = '81b21b9352f1fb9ccfeaf237f8547b985ddbf0cfd7ade7a4a8670b73a72b2cb5' }
        @{ Path = 'Sponza/glTF/Sponza.bin'; Sha256 = 'fdbdbfb6a76edeb6626f28a1401bc1536bb1c864131a64e90fbc3df2d2d191bd' }
        @{ Path = 'Sponza/glTF/Sponza.gltf'; Sha256 = '646c10cbc8fab990ca29f363e90e2d65155f3a3569506852eb1434a9465b9501' }
        @{ Path = 'Sponza/glTF/white.png'; Sha256 = 'e2ab2939dda535ad28779e41c20c98368f630f29c5824a0a5a430f47b3b6da12' }
    )
}

function Get-Sha256([string]$Path) {
    return (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToLowerInvariant()
}

$failed = 0
foreach ($model in $Assets.Keys) {
    if (($Restricted -contains $model) -and -not $IncludeRestricted) {
        Write-Host "skip $model (restricted license; pass -IncludeRestricted to fetch)"
        continue
    }
    $fetched = 0
    $cached = 0
    foreach ($entry in $Assets[$model]) {
        $relative = $entry.Path
        $expected = $entry.Sha256
        $target = Join-Path $Destination $relative
        if ((Test-Path -LiteralPath $target) -and ((Get-Sha256 $target) -eq $expected)) {
            $cached++
            continue
        }
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $target) | Out-Null
        $partial = "$target.part"
        Invoke-WebRequest -Uri "$BaseUrl/$relative" -OutFile $partial -UseBasicParsing
        $actual = Get-Sha256 $partial
        if ($actual -ne $expected) {
            Remove-Item -LiteralPath $partial -Force
            Write-Error "SHA-256 mismatch for $relative (expected $expected, got $actual)" -ErrorAction Continue
            $failed++
            continue
        }
        Move-Item -LiteralPath $partial -Destination $target -Force
        $fetched++
    }
    Write-Host "$model fetched=$fetched cached=$cached"
}

if ($failed -ne 0) {
    Write-Error "$failed file(s) failed verification"
    exit 1
}