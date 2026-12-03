---
title: "research-slide-design"
type: "app"
date: 2026-10-21
description: "学会発表・研究紹介のための、白黒基調・大きな文字・日英併記のスライド用デザインシステム。"
url: ""
repo: "https://github.com/shuccii/research-slide-design"
venue: "AI エージェント向けデザインシステム"
tech: ["Python", "python-pptx", "Markdown", "JSON"]
tags: ["スライド", "デザインシステム", "研究支援"]
image: "research-slide-design.png"
---

研究発表のスライドを、AI エージェントに仕様を読ませるだけで同じ見た目で作れるようにしたデザインシステム。
入口の `AGENTS.md` と本体の `DESIGN.md` に、文字・余白・表・色の規定とレイアウト18種をまとめている。

1 スライド 1 イシュー、日本語の下に小さく英語訳、表は色なしの黒罫線、色は役割を決めたものだけ。
同じ原稿から 16:9 と 4:3 の両方を組める。数式は LaTeX から PowerPoint のネイティブ数式に変換する。
