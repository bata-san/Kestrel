# core.math — 座標規約と型

Kestrel 全体で固定する規約。描画・物理・アセット取り込み・ゲームコードはすべてこれに合わせる。
変更する場合は、この文書と `mat.zig` / `quat.zig` のテストを同時に直すこと。

## 座標系

| 項目 | 規約 |
|---|---|
| 利き手 | **右手系**(`x × y = z`) |
| 上 | **+Y** |
| 前(カメラ・キャラクターの向き) | **−Z**(`Vec3.forward`) |
| 右 | **+X** |
| 単位 | 1.0 = 1 メートル、角度はラジアン |

glTF 2.0 と同じ規約(右手、+Y 上、モデルの正面は +Z を向き、カメラは −Z を見る)なので、glTF の取り込みで軸変換は要らない。

## 行列とベクトル

- 行列は **列優先(column-major)** で格納する。`Mat4.m[c * 4 + r]` が r 行 c 列。GLSL / Slang の既定(column-major)と同じ並びで、そのまま GPU バッファに書ける。
- ベクトルは**列ベクトル**: `M * v`。`a.mul(b)` は「先に b、次に a」を適用する。
- 合成の順は `world = parent * local`、`clip = proj * view * world`。
- `Transform`(TRS)の行列は `T * R * S`。
- クォータニオンは Hamilton 規約(`x, y, z` が虚部、`w` が実部)。回転は `q v q*`。`a.mul(b)` は「先に b、次に a」。正の角は右ねじ(軸の先から見て反時計回り)。
- オイラー角(`Quat.fromEuler` / `toEuler`)は `Vec3(x = pitch, y = yaw, z = roll)`、**内因性 Y-X-Z 順**: `q = yaw(Y) * pitch(X) * roll(Z)`。ジンバルロック時は roll = 0 に寄せる。

## 型とメモリ配置(`extern struct`)

| 型 | サイズ / アライン | 備考 |
|---|---|---|
| `Vec2` | 8 / 4 | |
| `Vec3` | 12 / 4 | 詰めて格納。演算は内部で `@Vector(4, f32)` に広げる |
| `Vec4`、`Quat` | 16 / 16 | |
| `Mat3` | 36 / 4 | 詰めて格納。std140/std430 の `mat3` とは並びが違うので GPU へは `Mat4` で渡す |
| `Mat4` | 64 / 16 | |
| `Transform` | 48 / 16 | rotation(16) + translation(12) + scale(12) |
| `Aabb`、`Sphere`、`Ray`、`Plane`、`Frustum` | | すべて `extern struct` |

## クリップ空間(Vulkan)と投影

Vulkan のクリップ空間は **X 右、Y 下、深度 0..1**(`-w ≤ x ≤ w`、`-w ≤ y ≤ w`、`0 ≤ z ≤ w`)。

- 投影行列は **Y 反転を行列に含める**(`m[1][1]` が負)。ビュー空間の +Y が画面の上に出る。描画側は**正の高さのビューポート**をそのまま使い、ビューポートでの Y 反転はしない。
- 画像の上下が保たれるので、見た目の巻き方向も保たれる。メッシュの表面は **反時計回り(CCW)**(glTF と同じ)で、パイプラインは `VK_FRONT_FACE_COUNTER_CLOCKWISE` + 背面カリング。
- 深度は **Reversed-Z**: near が 1、far が 0。深度テストは `VK_COMPARE_OP_GREATER_OR_EQUAL`(または `GREATER`)、深度クリアは **0.0**。浮動小数点深度(`D32_SFLOAT`)と組み合わせると遠方の精度が保たれる。

| 関数 | 写像 |
|---|---|
| `Mat4.perspectiveReversedZ(fovy, aspect, near, far)` | ビュー z = −near → 深度 1、z = −far → 深度 0 |
| `Mat4.perspectiveReversedZInfinite(fovy, aspect, near)` | far = ∞。深度 = near / (−z)。**既定のカメラはこれ**を使う |
| `Mat4.orthographicReversedZ(l, r, b, t, near, far)` | x∈[l,r]、y∈[b,t]、z∈[−near, −far] → 深度 1..0 |
| `Mat4.lookAt(eye, target, up)` / `lookTo` | 右手系のビュー行列。ビュー空間は +X 右、+Y 上、−Z 前 |

`fovy` は縦方向の画角(ラジアン)、`aspect` は幅 / 高さ。

## フラスタム

`Frustum.fromMatrix(proj * view)` は上のクリップ空間の不等式から 6 平面(左・右・下・上・near・far、法線は内向き)を取り出す。
無限遠投影では far 平面が退化する(法線 0)ので、「すべてを含む平面」として扱う。
`testSphere` / `testAabb` は `outside` / `intersects` / `inside` を返す。

## 乱数

`Pcg32` は PCG32(XSH-RR 64/32)。`Pcg32.init(seed, stream)` は参照実装の `pcg32_srandom_r(seed, stream)` と同じ列を出す(テストで既知の列と照合)。
シードが同じなら全プラットフォームで同じ列になる。ゲームの決定論(リプレイ)ではこれを使い、`std.Random` の実装には依存しない。
