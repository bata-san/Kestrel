# assets

参照アセットは `tools/fetch-assets.ps1` で `assets/external/` に取得する。`assets/external/` は `.gitignore` 済みで、**リポジトリには入れない**。

```
pwsh tools/fetch-assets.ps1                      # ライセンス上問題のないものだけ
pwsh tools/fetch-assets.ps1 -IncludeRestricted   # 下の「制限付き」も取得(読んでから使う)
```

取得元はすべて [KhronosGroup/glTF-Sample-Assets](https://github.com/KhronosGroup/glTF-Sample-Assets) のコミット
`e124e8d8d7330a5372bc2b4d00d39a4a9d7997ea` に固定し、ファイルごとに SHA-256 を検証する(スクリプト内に一覧)。
ライセンスは各モデルのディレクトリの `LICENSE.md`・`metadata.json`・`README.md` で 2026-11-27 に一次確認した。
モデルの `LICENSE.md` も一緒に `assets/external/<Model>/LICENSE.md` へ取得される。

## 既定で取得するもの

| アセット | 取得するファイル | ライセンス | 著作者表示(CC-BY は表示が必要) | 取得元 |
|---|---|---|---|---|
| BoxTextured | `glTF/`(.gltf + .bin + PNG)、`glTF-Binary/BoxTextured.glb` | CC-BY-4.0。テクスチャの Cesium ロゴは商標(LicenseRef-LegalMark-Cesium)で CC-BY の対象外 | "Box Textured" © 2017 Cesium, CC BY 4.0。Cesium ロゴは Cesium の商標 | `Models/BoxTextured` |
| MetalRoughSpheres | `glTF/`(.gltf + .bin + PNG) | CC-BY-4.0 | "Metal-Rough Spheres" © 2017 Analytical Graphics, Inc. (Ed Mackey), CC BY 4.0 | `Models/MetalRoughSpheres` |
| FlightHelmet | `glTF/`(.gltf + .bin + PNG 15 枚) | CC0-1.0(表示義務なし) | (任意)Gary Hsu による Maya からの変換 | `Models/FlightHelmet` |

CC-BY-4.0 の表示義務: 作品名・著作者・ライセンス名(リンク)・改変の有無を、そのアセットを含む配布物や画面写真の公開時に示す。
Kestrel は読み込み時に頂点を再構成(接線生成・溶接)しミップを作るが、元ファイルは改変しない。
メタ文書(`LICENSE.md`・`metadata.json`・`README.md`)は CC-BY-4.0(The Khronos Group)。

## 制限付き(既定では取得しない。`-IncludeRestricted` で取得)

タスク C2 の指示は Sponza と DamagedHelmet を挙げているが、一次確認の結果、どちらも「ライセンスが不明または非商用限定」に当たるため既定の取得対象から外した。
使うかどうかはプロジェクトとして判断すること(判断が出るまでは手元の計測用に留め、スクリーンショットや成果物を公開しない)。

| アセット | 取得するファイル | ライセンス(一次確認の内容) | 外した理由 | 取得元 |
|---|---|---|---|---|
| Sponza | `glTF/`(.gltf + .bin + JPEG/PNG 69 枚) | `LicenseRef-CRYENGINE-Agreement`(Cryengine Limited License Agreement、© 2016 Crytek)。リポジトリの `LICENSES/LicenseRef-CRYENGINE-Agreement.txt` は https://www.cryengine.com/ce-terms への参照だけ | CRYENGINE の利用規約は CRYENGINE で作るゲームを前提にした条文で、他エンジンでの利用可否が明示されていない(不明) | `Models/Sponza` |
| DamagedHelmet | `glTF-Binary/DamagedHelmet.glb` | CC-BY-4.0(ctxwing、2018、glTF への再構築)**と** CC-BY-NC-4.0(theblueturtle_、2016、元モデル) | 元モデルが非商用限定(CC-BY-NC-4.0)で、その派生物 | `Models/DamagedHelmet` |

代替の候補(どれも同じリポジトリ、ライセンスは metadata.json で確認済み): ヘルメット系は FlightHelmet(CC0、既定で取得)・SciFiHelmet(CC0)、
大きめの屋内/卓上シーンは ABeautifulGame(CC-BY-4.0)。Sponza 級の建築シーンで CC-BY 系のものは glTF-Sample-Assets には無い。

## Intel New Sponza(手動取得、リポジトリ外)

FBX ローダとテクスチャ圧縮(タスク C3)の計測用。`tools/fetch-assets.ps1` の対象外で、利用者が配布ページから手動で
ダウンロードしてリポジトリ外に展開する。**展開物・変換物・キャッシュ(KTX2)はコミットしない。**

| 項目 | 内容 |
|---|---|
| 作品 | Intel Sponza(New Sponza)。メインの FBX と、カーテンの追加パック |
| 著作者表示 | © Intel Corporation |
| ライセンス | CC-BY(配布ページの表記。**バージョンの記載なし**) |
| 取得元 | https://www.intel.com/content/www/us/en/developer/topic-technology/graphics-research/samples.html(2026-11-27 確認) |
| 取得方法 | 利用者が手動でダウンロード(2026-11-27)。エージェントはダウンロードしていない |
| 使ったファイル | `New_Sponza_001_fbx.zip`(FBX 本体)、`textures_01.zip` / `textures_02.zip` / `textures_03.zip`(4096² PNG 149 枚)、`NewSponza_Curtains_FBX.zip` と `curtain_textures.zip`(カーテン、PNG 12 枚)。3ds Max ファイル(`New_Sponza_002_maxfile.zip`)は使わない・展開しない |
| 展開先(例) | `E:\KestrelAssets\IntelSponza\<zip 名>\`(zip ごとに空の新規ディレクトリへ)。キャッシュは `E:\KestrelAssets\cache\` |

未確定の点: 配布ページは CC-BY とだけ記し、バージョン(3.0 / 4.0 など)を示していない。また Intel サイト全体の
利用規約(Intel Terms of Use)がサンプルのダウンロードにどう関わるかは確認できていない。CC-BY として扱う場合は、
画面写真などを公開するときに作品名・© Intel Corporation・CC-BY・改変の有無(Kestrel は読み込み時に
テクスチャを縮小・BC 圧縮し、頂点を再構成する)を示す。プロジェクトとしての利用判断が出るまでは手元の計測用に留める。

読み込み例(テクスチャはファイル名で探すので、展開したディレクトリを `--search-dir` に並べる):

```
zig build asset-info -Doptimize=ReleaseFast -- E:/KestrelAssets/IntelSponza/New_Sponza_001_fbx/New_Sponza_001.fbx ^
  --compress bc --cache-dir E:/KestrelAssets/cache ^
  --search-dir E:/KestrelAssets/IntelSponza/textures_01 --search-dir E:/KestrelAssets/IntelSponza/textures_02 ^
  --search-dir E:/KestrelAssets/IntelSponza/textures_03
```

`zig build test` の統合テスト(`src/asset/fbx/tests.zig`)は `E:/KestrelAssets/IntelSponza`(環境変数
`KESTREL_SPONZA_DIR` で変更可)に無ければ `error.SkipZigTest` になる。
