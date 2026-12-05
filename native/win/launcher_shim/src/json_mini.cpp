#include "json_mini.hpp"

#include <cctype>
#include <cstdio>
#include <limits>

namespace ainet::json {

namespace {

class Parser {
 public:
  explicit Parser(const std::string& src) : src_(src) {}

  std::optional<JsonValue> parseRoot() {
    skipWs();
    auto val = parseValue(0);
    if (!val.has_value()) {
      return std::nullopt;
    }
    skipWs();
    if (pos_ != src_.size()) {
      return std::nullopt;
    }
    return val;
  }

 private:
  const std::string& src_;
  size_t pos_ = 0;

  void skipWs() {
    while (pos_ < src_.size()) {
      char c = src_[pos_];
      if (c == ' ' || c == '\t' || c == '\r' || c == '\n') {
        ++pos_;
      } else {
        break;
      }
    }
  }

  std::optional<JsonValue> parseValue(int depth) {
    if (depth > 64 || pos_ >= src_.size()) {
      return std::nullopt;
    }
    char c = src_[pos_];
    if (c == '{') return parseObject(depth + 1);
    if (c == '[') return parseArray(depth + 1);
    if (c == '"') {
      auto s = parseString();
      if (!s.has_value()) return std::nullopt;
      return JsonValue(std::move(*s));
    }
    if (c == 't' && src_.compare(pos_, 4, "true") == 0) {
      pos_ += 4;
      return JsonValue(true);
    }
    if (c == 'f' && src_.compare(pos_, 5, "false") == 0) {
      pos_ += 5;
      return JsonValue(false);
    }
    if (c == 'n' && src_.compare(pos_, 4, "null") == 0) {
      pos_ += 4;
      return JsonValue(nullptr);
    }
    if (c == '-' || std::isdigit(static_cast<unsigned char>(c))) {
      return parseInt();
    }
    return std::nullopt;
  }

  std::optional<std::string> parseString() {
    if (pos_ >= src_.size() || src_[pos_] != '"') {
      return std::nullopt;
    }
    ++pos_;
    std::string out;
    while (pos_ < src_.size()) {
      char c = src_[pos_++];
      if (c == '"') {
        return out;
      }
      if (static_cast<unsigned char>(c) < 0x20) {
        return std::nullopt;
      }
      if (c == '\\') {
        if (pos_ >= src_.size()) return std::nullopt;
        char esc = src_[pos_++];
        switch (esc) {
          case '"': out.push_back('"'); break;
          case '\\': out.push_back('\\'); break;
          case '/': out.push_back('/'); break;
          case 'b': out.push_back('\b'); break;
          case 'f': out.push_back('\f'); break;
          case 'n': out.push_back('\n'); break;
          case 'r': out.push_back('\r'); break;
          case 't': out.push_back('\t'); break;
          case 'u': {
            if (pos_ + 4 > src_.size()) return std::nullopt;
            uint32_t cp = 0;
            for (int i = 0; i < 4; ++i) {
              char h = src_[pos_++];
              cp <<= 4;
              if (h >= '0' && h <= '9') cp |= static_cast<uint32_t>(h - '0');
              else if (h >= 'a' && h <= 'f') cp |= static_cast<uint32_t>(h - 'a' + 10);
              else if (h >= 'A' && h <= 'F') cp |= static_cast<uint32_t>(h - 'A' + 10);
              else return std::nullopt;
            }
            if (cp <= 0x7F) {
              out.push_back(static_cast<char>(cp));
            } else if (cp <= 0x7FF) {
              out.push_back(static_cast<char>(0xC0 | ((cp >> 6) & 0x1F)));
              out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
            } else {
              out.push_back(static_cast<char>(0xE0 | ((cp >> 12) & 0x0F)));
              out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
              out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
            }
            break;
          }
          default:
            return std::nullopt;
        }
      } else {
        out.push_back(c);
      }
    }
    return std::nullopt;
  }

  std::optional<JsonValue> parseInt() {
    size_t start = pos_;
    if (src_[pos_] == '-') ++pos_;
    if (pos_ >= src_.size() || !std::isdigit(static_cast<unsigned char>(src_[pos_]))) {
      return std::nullopt;
    }
    while (pos_ < src_.size() && std::isdigit(static_cast<unsigned char>(src_[pos_]))) {
      ++pos_;
    }
    // Skip fractional/exponent part safely if present, truncating to int64.
    bool hasFloat = false;
    if (pos_ < src_.size() && src_[pos_] == '.') {
      hasFloat = true;
      ++pos_;
      if (pos_ >= src_.size() || !std::isdigit(static_cast<unsigned char>(src_[pos_]))) {
        return std::nullopt;
      }
      while (pos_ < src_.size() && std::isdigit(static_cast<unsigned char>(src_[pos_]))) {
        ++pos_;
      }
    }
    if (pos_ < src_.size() && (src_[pos_] == 'e' || src_[pos_] == 'E')) {
      hasFloat = true;
      ++pos_;
      if (pos_ < src_.size() && (src_[pos_] == '+' || src_[pos_] == '-')) ++pos_;
      if (pos_ >= src_.size() || !std::isdigit(static_cast<unsigned char>(src_[pos_]))) {
        return std::nullopt;
      }
      while (pos_ < src_.size() && std::isdigit(static_cast<unsigned char>(src_[pos_]))) {
        ++pos_;
      }
    }
    try {
      std::string token = src_.substr(start, pos_ - start);
      if (hasFloat) {
        return JsonValue(static_cast<int64_t>(std::stod(token)));
      }
      return JsonValue(static_cast<int64_t>(std::stoll(token)));
    } catch (...) {
      return std::nullopt;
    }
  }

  std::optional<JsonValue> parseArray(int depth) {
    ++pos_;  // '['
    JsonArray arr;
    skipWs();
    if (pos_ < src_.size() && src_[pos_] == ']') {
      ++pos_;
      return JsonValue(std::move(arr));
    }
    while (pos_ < src_.size()) {
      auto item = parseValue(depth);
      if (!item.has_value()) return std::nullopt;
      arr.push_back(std::move(*item));
      skipWs();
      if (pos_ >= src_.size()) return std::nullopt;
      if (src_[pos_] == ']') {
        ++pos_;
        return JsonValue(std::move(arr));
      }
      if (src_[pos_] != ',') return std::nullopt;
      ++pos_;
      skipWs();
    }
    return std::nullopt;
  }

  std::optional<JsonValue> parseObject(int depth) {
    ++pos_;  // '{'
    JsonObject obj;
    skipWs();
    if (pos_ < src_.size() && src_[pos_] == '}') {
      ++pos_;
      return JsonValue(std::move(obj));
    }
    while (pos_ < src_.size()) {
      skipWs();
      auto key = parseString();
      if (!key.has_value()) return std::nullopt;
      skipWs();
      if (pos_ >= src_.size() || src_[pos_] != ':') return std::nullopt;
      ++pos_;
      skipWs();
      auto val = parseValue(depth);
      if (!val.has_value()) return std::nullopt;
      obj[std::move(*key)] = std::move(*val);
      skipWs();
      if (pos_ >= src_.size()) return std::nullopt;
      if (src_[pos_] == '}') {
        ++pos_;
        return JsonValue(std::move(obj));
      }
      if (src_[pos_] != ',') return std::nullopt;
      ++pos_;
    }
    return std::nullopt;
  }
};

void escapeString(const std::string& s, std::string& out) {
  out.push_back('"');
  for (unsigned char c : s) {
    switch (c) {
      case '"': out += "\\\""; break;
      case '\\': out += "\\\\"; break;
      case '\b': out += "\\b"; break;
      case '\f': out += "\\f"; break;
      case '\n': out += "\\n"; break;
      case '\r': out += "\\r"; break;
      case '\t': out += "\\t"; break;
      default:
        if (c < 0x20) {
          char buf[8];
          std::snprintf(buf, sizeof(buf), "\\u%04x", static_cast<unsigned int>(c));
          out += buf;
        } else {
          out.push_back(static_cast<char>(c));
        }
        break;
    }
  }
  out.push_back('"');
}

void dumpRec(const JsonValue& val, int indent, int level, std::string& out) {
  if (val.isNull()) {
    out += "null";
  } else if (val.isBool()) {
    out += std::get<bool>(val.data) ? "true" : "false";
  } else if (val.isInt()) {
    out += std::to_string(std::get<int64_t>(val.data));
  } else if (val.isString()) {
    escapeString(std::get<std::string>(val.data), out);
  } else if (val.isArray()) {
    const auto& arr = std::get<JsonArray>(val.data);
    if (arr.empty()) {
      out += "[]";
      return;
    }
    out.push_back('[');
    for (size_t i = 0; i < arr.size(); ++i) {
      if (indent > 0) {
        out.push_back('\n');
        out.append(static_cast<size_t>((level + 1) * indent), ' ');
      }
      dumpRec(arr[i], indent, level + 1, out);
      if (i + 1 < arr.size()) out.push_back(',');
    }
    if (indent > 0) {
      out.push_back('\n');
      out.append(static_cast<size_t>(level * indent), ' ');
    }
    out.push_back(']');
  } else if (val.isObject()) {
    const auto& obj = std::get<JsonObject>(val.data);
    if (obj.empty()) {
      out += "{}";
      return;
    }
    out.push_back('{');
    size_t idx = 0;
    for (const auto& [k, v] : obj) {
      if (indent > 0) {
        out.push_back('\n');
        out.append(static_cast<size_t>((level + 1) * indent), ' ');
      }
      escapeString(k, out);
      out += (indent > 0) ? ": " : ":";
      dumpRec(v, indent, level + 1, out);
      if (++idx < obj.size()) out.push_back(',');
    }
    if (indent > 0) {
      out.push_back('\n');
      out.append(static_cast<size_t>(level * indent), ' ');
    }
    out.push_back('}');
  }
}

}  // namespace

std::string JsonValue::getString(const std::string& key, const std::string& fallback) const {
  const auto* obj = asObject();
  if (!obj) return fallback;
  auto it = obj->find(key);
  if (it != obj->end() && it->second.isString()) {
    return std::get<std::string>(it->second.data);
  }
  return fallback;
}

int64_t JsonValue::getInt(const std::string& key, int64_t fallback) const {
  const auto* obj = asObject();
  if (!obj) return fallback;
  auto it = obj->find(key);
  if (it != obj->end() && it->second.isInt()) {
    return std::get<int64_t>(it->second.data);
  }
  return fallback;
}

std::vector<std::string> JsonValue::getStringArray(const std::string& key) const {
  std::vector<std::string> out;
  const auto* obj = asObject();
  if (!obj) return out;
  auto it = obj->find(key);
  if (it == obj->end() || !it->second.isArray()) return out;
  for (const auto& elem : *it->second.asArray()) {
    if (elem.isString()) {
      out.push_back(std::get<std::string>(elem.data));
    }
  }
  return out;
}

std::optional<JsonValue> parseJson(const std::string& input) {
  Parser p(input);
  return p.parseRoot();
}

std::string dumpJson(const JsonValue& val, int indent) {
  std::string out;
  dumpRec(val, indent, 0, out);
  out.push_back('\n');
  return out;
}

}  // namespace ainet::json
