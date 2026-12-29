package main

import "testing"

// What openssl passwd makes of them, which is what the loaders use.
func TestVerify(t *testing.T) {
	for _, c := range []struct{ pass, hash string }{
		{"Hello world!", "$6$saltstring$svn8UoSVapNtMuq1ukKS4tPQd8iKwSMHWjl/O817G3uBnIFNjnQJuesI68u4OTLiBFdcbYEdFCoEOfaS35inz1"},
		{"a", "$5$Ab.9/zQ$iwBBn85kKAIi2x19M/c7ERAYE3DBgnUG.SeXX509c70"},
		{"a", "$6$Ab.9/zQ$.jCHjk73XaZyxvOEZ2sunPUzCKobA51XF.I2qzrPaxMBX1mXx0zjcfpoauNpqaQhVIp5gccLzC4bXYeEelqMH."},
		{"Hello world!", "$5$Ab.9/zQ$ikq1XXWR53T/TlIiUZr48N3Kk73K4J7TcAIMbb/U5k1"},
		{"Hello world!", "$6$Ab.9/zQ$4ivTvIOOB2Fo6xgmZ30bKIS.sscEx/jLKx9bxQSpd0gyYu6EnuncHyp08xZ4Nfs3LLGh6uQzKr54MTfdfgzjf0"},
		{"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx", "$5$Ab.9/zQ$KPaBLWP5iuWZ9JeKumVdXd4L.4uR9dxjeU08U7JPKL."},
		{"xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx", "$6$Ab.9/zQ$owUWxW7/OXkvkPUWXtb4DWdtBhaox/E3dDV21F.42AAV.hIue7hPrOs.xsL1dm74CZQUICqyybW15HikXRpEx1"},
		{"yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy", "$5$Ab.9/zQ$fl4ZiJ76w7/VzolxmqNJFFlkDTA/0bqvwNeRZ8UHLP8"},
		{"yyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyyy", "$6$Ab.9/zQ$fsvso.LK7CIiuRAQmlBMgX0czxmVCljh6M3i7jWqL0H4R.weilmrDHheqiyFYu6/6ivg.EK8Op4OPbuq9n7Z/."},
		{"pässwörd", "$5$Ab.9/zQ$i0FkiW9fmg9NcaGMyKjhxIFneHEE84viS35z4lBSHy6"},
		{"pässwörd", "$6$Ab.9/zQ$6MXB9T5L4kt0IsIZlghbbsxChF9.KbuAoQ1E9sQtU1kU6Zrw4uWZrDm9vusFbb1h5V2GdSLwmWJnMg0/xE2GE1"},
	} {
		if !verify(c.pass, c.hash) {
			t.Errorf("%q is not taken for %s", c.pass, c.hash)
		}
		if verify(c.pass+"x", c.hash) || verify("", c.hash) {
			t.Errorf("a wrong password is taken for %s", c.hash)
		}
	}
	for _, h := range []string{"", "*", "!", "$1$a$b", "$6$", "$6$rounds=x$a$b"} {
		if verify("", h) || verify("arc", h) {
			t.Errorf("the hash %q lets someone in", h)
		}
	}
}
