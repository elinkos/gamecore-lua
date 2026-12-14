# examples/guihe/content —— 内容来源与许可

## mud-rooms.json

- 复制自原工程：`D:/proj/iml/iml/data/mud-rooms.json`（复制时未做任何修改）。
- 说明：正式 JSON 内容包中的 MUD 房间/交互对象定义；本示例直接复用其语义。

## story/zyty-guihe.story.json

- 复制自原工程：`D:/proj/iml/iml/data/story/zyty-guihe.story.json`（复制时未做任何修改）。
- 说明：「归鹤渡」剧情段（阿芦问答、阵眼检视）。

## game-config.json

- 本示例专用的新文件（不是原工程副本）：只包含 lua-rpg 内核第一阶段消费的配置子集
  （gameId / initialMudRoomId / postStorySandbox* / textPlaceholders）。
- 字段名与语义对齐原工程 `D:/proj/iml/iml/data/game-config.json` 的对应键；
  `initialMudRoomId` 在原工程中为空串（由开局剧情流程填充），本示例直接设为
  归鹤渡入口，作为内容注入（内核不写死任何地点 id）。

## 字体

- `assets/fonts/HarmonyOS_SansSC_Regular.ttf` 与 `HarmonyOS-Sans-LICENSE.txt`
  复制自原工程 `D:/proj/iml/iml/assets/font/`，许可见随附 LICENSE 文件（HarmonyOS Sans 字体许可）。
