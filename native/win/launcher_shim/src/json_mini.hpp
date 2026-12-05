#pragma once

#include <cstdint>
#include <map>
#include <optional>
#include <string>
#include <variant>
#include <vector>

namespace ainet::json {

struct JsonValue;
using JsonArray = std::vector<JsonValue>;
using JsonObject = std::map<std::string, JsonValue>;

struct JsonValue {
  using Storage = std::variant<std::nullptr_t, bool, int64_t, std::string, JsonArray, JsonObject>;
  Storage data{nullptr};

  JsonValue() = default;
  JsonValue(std::nullptr_t) : data(nullptr) {}
  JsonValue(bool b) : data(b) {}
  JsonValue(int i) : data(static_cast<int64_t>(i)) {}
  JsonValue(int64_t i) : data(i) {}
  JsonValue(const char* s) : data(std::string(s ? s : "")) {}
  JsonValue(std::string s) : data(std::move(s)) {}
  JsonValue(JsonArray arr) : data(std::move(arr)) {}
  JsonValue(JsonObject obj) : data(std::move(obj)) {}

  bool isNull() const { return std::holds_alternative<std::nullptr_t>(data); }
  bool isBool() const { return std::holds_alternative<bool>(data); }
  bool isInt() const { return std::holds_alternative<int64_t>(data); }
  bool isString() const { return std::holds_alternative<std::string>(data); }
  bool isArray() const { return std::holds_alternative<JsonArray>(data); }
  bool isObject() const { return std::holds_alternative<JsonObject>(data); }

  const JsonObject* asObject() const { return std::get_if<JsonObject>(&data); }
  JsonObject* asObjectMut() { return std::get_if<JsonObject>(&data); }
  const JsonArray* asArray() const { return std::get_if<JsonArray>(&data); }

  std::string getString(const std::string& key, const std::string& fallback = "") const;
  int64_t getInt(const std::string& key, int64_t fallback = 0) const;
  std::vector<std::string> getStringArray(const std::string& key) const;
};

std::optional<JsonValue> parseJson(const std::string& input);
std::string dumpJson(const JsonValue& val, int indent = 2);

}  // namespace ainet::json
