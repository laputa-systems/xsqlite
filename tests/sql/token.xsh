##! Native tests for the SQLite SQL lexer.

use src.sql.token

pure texts(sql: Str) -> List[Str] {
  [tok.text for tok in token.tokenize(sql)]
}

pure first_kind(sql: Str) -> token.TokKind {
  token.tokenize(sql)[0].kind
}

test token_words_and_operators {
  let sql = "SELECT a.b, 1+2*3, x->>'y', a||b, c<=d, e!=f, g<>h, i==j, k<<1, m>>1"
  let toks = token.tokenize(sql)
  assert toks[0].kind == token.Word, "first token is a word"
  let texts_out = texts(sql)
  assert "->>" in texts_out and "||" in texts_out and "<=" in texts_out and "!=" in texts_out, "operators tokenize"
  assert "<>" in texts_out and "==" in texts_out and "<<" in texts_out and ">>" in texts_out, "more operators tokenize"
  assert toks[toks.len() - 1].kind == token.Eof, "token list ends with EOF"
}

pure one(sql: Str) -> token.Tok {
  token.tokenize(sql)[0]
}

test token_literals {
  assert one("NULL").text == "NULL", "NULL is a word"
  assert one("TRUE").text == "TRUE", "TRUE is a word"
  assert one("FALSE").text == "FALSE", "FALSE is a word"
  match one("'a''b'").kind {
    token.StringLit(s) => assert s == "a'b", "embedded quote",
    else => assert false, "string literal"
  }
  match one("x'00ff'").kind {
    token.BlobLit(hex) => assert hex == "00ff", "blob hex",
    else => assert false, "blob literal"
  }
  match one("0x1_F").kind {
    token.IntLit(v) => assert v == 31, "hex with underscore",
    else => assert false, "hex literal"
  }
  match one("0xFFFFFFFFFFFFFFFF").kind {
    token.IntLit(v) => assert v == -1, "hex wraps as signed 64-bit",
    else => assert false, "hex wrap"
  }
  match one("0x8000000000000000").kind {
    token.IntLit(v) => assert v == -9223372036854775807 - 1, "hex minimum integer",
    else => assert false, "hex minimum"
  }
  match one("0x10000000000000000").kind {
    token.HexBig => assert true, "hex overflow is a separate token kind",
    else => assert false, "hex big"
  }
  match one("1_000").kind {
    token.IntLit(v) => assert v == 1000, "digit separator",
    else => assert false, "separator literal"
  }
  match one("9223372036854775808").kind {
    token.RealLit(f) => assert f > 9.0e18, "overflow integer becomes real",
    else => assert false, "overflow real"
  }
  match one("1.5e2").kind {
    token.RealLit(f) => assert f == 150.0, "float literal",
    else => assert false, "float"
  }
  match one(".5").kind {
    token.RealLit(f) => assert f == 0.5, "leading dot fraction",
    else => assert false, "leading dot"
  }
  match one("1.").kind {
    token.RealLit(f) => assert f == 1.0, "trailing dot fraction",
    else => assert false, "trailing dot"
  }
}

test token_quoted_identifiers {
  let toks = token.tokenize("\"a\"\"b\" [c] `d``e` 'f''g'")
  match toks[0].kind {
    token.Quoted(style, decoded) => {
      assert style == token.Double, "double style"
      assert decoded == "a\"b", "double quote escape"
    },
    else => assert false, "double quoted"
  }
  match toks[1].kind {
    token.Quoted(style, decoded) => {
      assert style == token.Bracket, "bracket style"
      assert decoded == "c", "bracket content"
    },
    else => assert false, "bracket quoted"
  }
  match toks[2].kind {
    token.Quoted(style, decoded) => {
      assert style == token.Backtick, "backtick style"
      assert decoded == "d`e", "backtick escape"
    },
    else => assert false, "backtick quoted"
  }
  match toks[3].kind {
    token.StringLit(decoded) => assert decoded == "f'g", "single quote string",
    else => assert false, "single quoted"
  }
}

test token_parameters {
  let toks = token.tokenize("? ?12 :a @b $c::d(x)")
  match toks[0].kind {
    token.Param(spec) => assert spec.kind == token.Anonymous, "anonymous parameter",
    else => assert false, "question mark"
  }
  match toks[1].kind {
    token.Param(spec) => {
      assert spec.kind == token.Numbered, "numbered kind"
      assert spec.number == 12, "numbered value"
    },
    else => assert false, "numbered parameter"
  }
  match toks[2].kind {
    token.Param(spec) => {
      assert spec.kind == token.Named, "named kind"
      assert spec.name == ":a", "named spelling"
    },
    else => assert false, "colon parameter"
  }
  match toks[3].kind {
    token.Param(spec) => assert spec.name == "@b", "at parameter",
    else => assert false, "at parameter"
  }
  match toks[4].kind {
    token.Param(spec) => assert spec.name == "$c::d(x)", "dollar suffix parameter",
    else => assert false, "dollar parameter"
  }
}

test token_comments_and_spaces {
  let toks = token.tokenize("  -- line\nSELECT /* block */ 1 ; ")
  assert toks.len() == 4, "only SELECT, 1, ; and EOF survive"
  assert toks[0].text == "SELECT", "first token after comment"
  assert toks[1].text == "1", "literal after block comment"
  assert toks[2].text == ";", "semicolon"
  let open = token.tokenize("SELECT 1 /* x")
  assert open.len() == 3, "unterminated block comment with content is ignored"
  let bare = token.tokenize("SELECT 1 /*")
  assert bare.len() == 5, "bare unterminated comment leaves slash and star"
}

test token_illegal_spans {
  let cases = [
    ["SELECT 'abc", "'abc"],
    ["SELECT \"abc", "\"abc"],
    ["SELECT [abc", "[abc"],
    ["SELECT `abc", "`abc"],
    ["SELECT x'0'", "x'0'"],
    ["SELECT x'zz'", "x'zz'"],
    ["SELECT 1__2", "1__2"],
    ["SELECT 1_", "1_"],
    ["SELECT 0x", "0x"],
    ["SELECT 0x_1", "0x_1"],
    ["SELECT 1e", "1e"],
    ["SELECT 1e+", "1e"],
    ["SELECT 1_.5", "1_.5"],
    ["SELECT 1._5", "1._5"],
    ["SELECT 1.5_", "1.5_"],
    ["SELECT 1abc", "1abc"],
    ["SELECT :", ":"],
    ["SELECT @", "@"],
    ["SELECT $", "$"]
  ]
  for pair in cases {
    let toks = token.tokenize(pair[0])
    let last = toks[toks.len() - 1]
    assert last.kind == token.Eof, "EOF is appended"
    match toks[toks.len() - 2].kind {
      token.Illegal => assert toks[toks.len() - 2].text == pair[1], f"illegal span for {pair[0]}",
      else => assert false, f"expected illegal token for {pair[0]}"
    }
  }
}

test token_reserved_keywords {
  assert token.is_reserved_keyword("select"), "SELECT is reserved"
  assert token.is_reserved_keyword("Select"), "keyword folding is ASCII case-insensitive"
  assert !token.is_reserved_keyword("key"), "KEY is a fallback keyword"
  assert !token.is_reserved_keyword("temp"), "TEMP is a fallback keyword"
  assert token.is_reserved_keyword("returning"), "RETURNING is reserved in SQLite 3.54"
}
