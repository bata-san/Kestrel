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
