package updater

import "testing"

// 两种包格式的版本串必须得到同样的序号，否则面板会认为「apk 版是另一个更低/更高的版本」。
func TestParseVersionFormats(t *testing.T) {
	cases := []string{
		"v1.15.0+git20261202.9d1d019", // ipk 时代（仓库 .upstream-version 原样）
		"v1.15.0_git20261202~9d1d019", // apk 时代（apk 版本语法）
	}
	var first parsedVersion
	for i, c := range cases {
		v, ok := parseVersion(c)
		if !ok {
			t.Fatalf("parseVersion(%q) = false", c)
		}
		if i == 0 {
			first = v
			continue
		}
		if v.ordinal != first.ordinal {
			t.Fatalf("两种写法序号不一致：%d vs %d", v.ordinal, first.ordinal)
		}
	}

	// 日期更晚的必须是「更新」，同日 sha 更大的也算更新。
	older, _ := parseVersion("v1.15.0_git20261201~47e040e")
	newer, _ := parseVersion("v1.15.0_git20261202~9d1d019")
	if newer.ordinal <= older.ordinal {
		t.Fatalf("20261202 应大于 20261201：%d vs %d", newer.ordinal, older.ordinal)
	}

	// 非法值仍然要被拒绝。
	for _, bad := range []string{"1.15.0", "v1.15.0_git20261202", "v1.15.0_git20261332~9d1d019"} {
		if _, ok := parseVersion(bad); ok {
			t.Fatalf("parseVersion(%q) 不该通过", bad)
		}
	}
}
