defmodule Bier.CsvTest do
  use ExUnit.Case, async: true

  alias Bier.Csv

  describe "parse/1" do
    test "splits records on LF, CRLF and CR, and fields on commas" do
      assert Csv.parse("a,b\n1,2\r\n3,4\r5,6") ==
               {:ok, [["a", "b"], ["1", "2"], ["3", "4"], ["5", "6"]]}
    end

    test "a trailing line end does not start another record" do
      assert Csv.parse("a,b\n1,2\n") == {:ok, [["a", "b"], ["1", "2"]]}
      assert Csv.parse("a,b\r\n1,2\r\n") == {:ok, [["a", "b"], ["1", "2"]]}
    end

    test "keeps empty fields, at either end of a record too" do
      assert Csv.parse("a,b,c\n,,\n1,,\n,,3") ==
               {:ok, [["a", "b", "c"], ["", "", ""], ["1", "", ""], ["", "", "3"]]}
    end

    test "trims nothing" do
      assert Csv.parse(" a , b\n 1 ,\t2 ") == {:ok, [[" a ", " b"], [" 1 ", "\t2 "]]}
    end

    test "a quoted field may hold a comma, a line break and a doubled quote" do
      assert Csv.parse(~s(a,b\n"x, y","say ""hi"""\n"two\r\nlines",z)) ==
               {:ok, [["a", "b"], ["x, y", ~s(say "hi")], ["two\r\nlines", "z"]]}
    end

    test "a quoted field may be empty, or only quotes" do
      assert Csv.parse(~s(a,b\n"",""""\n)) == {:ok, [["a", "b"], ["", ~s(")]]}
    end

    test "skips blank lines, wherever they are" do
      assert Csv.parse("\n\na\n\n\n1\n\n") == {:ok, [["a"], ["1"]]}
      assert Csv.parse("") == {:ok, []}
      assert Csv.parse("\r\n\r\n") == {:ok, []}
    end

    test "takes bytes as they are" do
      assert Csv.parse("naïve,日本\n" <> <<0xFF>> <> ",x") ==
               {:ok, [["naïve", "日本"], [<<0xFF>>, "x"]]}
    end

    test "refuses quoting that is not well-formed" do
      assert Csv.parse(~s(a\n"never closed)) == {:error, :invalid_csv}
      assert Csv.parse(~s(a\n"closed"then more)) == {:error, :invalid_csv}
      assert Csv.parse(~s(a\nbare"quote)) == {:error, :invalid_csv}
      assert Csv.parse(~s(a\n"x" ,y)) == {:error, :invalid_csv}
    end
  end
end
