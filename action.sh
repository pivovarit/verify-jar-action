#!/usr/bin/env bash
set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m'

DIR="${INPUT_DIRECTORY}"
MAX_CHECKS="${INPUT_MAX_CHECKS:-0}"
FAIL_ON_VIOLATION="${INPUT_FAIL_ON_VIOLATION:-true}"

invalid_input() {
  echo -e "${RED}ERROR: invalid $1: '$2' (expected $3)${NC}"
  exit 1
}

if [ -n "${INPUT_JAVA_VERSION:-}" ]; then
  [[ "$INPUT_JAVA_VERSION" =~ ^[1-9][0-9]*$ ]] ||
    invalid_input "java-version" "$INPUT_JAVA_VERSION" "a number, e.g. 8, 11, 17"
  BYTECODE_VERSION=$(( INPUT_JAVA_VERSION + 44 ))
else
  BYTECODE_VERSION="${INPUT_BYTECODE_VERSION:-52}"
  [[ "$BYTECODE_VERSION" =~ ^[1-9][0-9]*$ ]] ||
    invalid_input "bytecode-version" "$BYTECODE_VERSION" "a number, e.g. 52, 55, 61"
fi

[[ "$MAX_CHECKS" =~ ^[0-9]+$ ]] ||
  invalid_input "max-checks" "$MAX_CHECKS" "a non-negative number"

case "$FAIL_ON_VIOLATION" in
  true|True|TRUE) FAIL_ON_VIOLATION="true" ;;
  false|False|FALSE) FAIL_ON_VIOLATION="false" ;;
  *) invalid_input "fail-on-violation" "$FAIL_ON_VIOLATION" "true or false" ;;
esac

echo -e "${BLUE}Scanning JARs in: $DIR${NC}"

if [ ! -d "$DIR" ]; then
  echo -e "${RED}ERROR: Directory does not exist: $DIR${NC}"
  exit 1
fi

# no mapfile, macOS ships with bash 3.2
JARS=()
while IFS= read -r -d '' jar_path; do
  JARS+=("$jar_path")
done < <(find "$DIR" -type f -name "*.jar" ! -name "*-javadoc.jar" ! -name "*-sources.jar" ! -name "*-test-sources.jar" -print0)

if [ "${#JARS[@]}" -eq 0 ]; then
  echo -e "${RED}ERROR: No .jar files found in $DIR${NC}"
  exit 1
fi

echo -e "${GREEN}Found ${#JARS[@]} JAR(s)${NC}"

SUMMARY_ROWS=""
FAILURE_DETAILS=""
HAS_FAILURES=0

write_summary() {
  [ -n "${GITHUB_STEP_SUMMARY:-}" ] || return 0
  [ -n "$SUMMARY_ROWS" ] || return 0
  {
    echo "## JAR Version Check"
    echo ""
    echo "Allowed: bytecode \`$BYTECODE_VERSION\`"
    echo ""
    echo "| JAR | Classes Checked | Result |"
    echo "| --- | --- | --- |"
    printf "%b" "$SUMMARY_ROWS"
    if [ -n "$FAILURE_DETAILS" ]; then
      echo ""
      echo "### Violations"
      echo ""
      printf "%b" "$FAILURE_DETAILS"
    fi
  } >> "$GITHUB_STEP_SUMMARY"
}

trap write_summary EXIT

for JAR_FILE in "${JARS[@]}"; do
  echo ""
  echo -e "${BLUE}Checking $JAR_FILE${NC}"

  classes=$(jar tf "$JAR_FILE" | grep '\.class$' | grep -vE 'module-info|package-info' || true)

  # META-INF/versions/N is only visible to Java N and newer
  classes=$(awk -F/ -v allowed="$((BYTECODE_VERSION - 44))" \
    '!(/^META-INF\/versions\/[0-9]+\// && $3 + 0 > allowed + 0)' <<< "$classes")

  if [ -z "$classes" ]; then
    echo -e "  ${YELLOW}(no class files, skipping)${NC}"
    SUMMARY_ROWS+="| \`$(basename "$JAR_FILE")\` | 0 | ⚠️ No classes |\n"
    continue
  fi

  class_list="$classes"
  if [ "$MAX_CHECKS" -gt 0 ]; then
    class_list=$(head -n "$MAX_CHECKS" <<< "$classes")
  fi

  JAR_CHECKED=0
  JAR_FAILED=0
  JAR_VIOLATIONS=""

  while read -r f; do
    # drain the rest of the class, otherwise unzip dies with SIGPIPE on classes larger than the pipe buffer
    if ! bytes=$(unzip -p "$JAR_FILE" "$f" 2>/dev/null | { od -An -N8 -tu1; cat > /dev/null; }); then
      echo -e "  ${YELLOW}$f ${CYAN}->${YELLOW} skipped (could not read class)${NC}"
      continue
    fi

    major=$(awk 'NF>=8 {print $7 * 256 + $8}' <<< "$bytes")

    if [ -z "$major" ]; then
      echo -e "  ${YELLOW}$f ${CYAN}->${YELLOW} skipped (no major version found)${NC}"
      continue
    fi

    JAR_CHECKED=$((JAR_CHECKED + 1))

    if [ "$major" -gt "$BYTECODE_VERSION" ]; then
      if [ "$FAIL_ON_VIOLATION" = "true" ]; then
        echo -e "  ${RED}ERROR: $f — bytecode $major exceeds allowed $BYTECODE_VERSION${NC}"
      else
        echo -e "  ${YELLOW}WARNING: $f — bytecode $major exceeds allowed $BYTECODE_VERSION${NC}"
      fi
      JAR_FAILED=$((JAR_FAILED + 1))
      JAR_VIOLATIONS+="| \`$f\` | $major | $BYTECODE_VERSION |\n"
    fi
  done < <(echo "$class_list")

  if [ "$JAR_FAILED" -gt 0 ]; then
    HAS_FAILURES=1
    if [ "$FAIL_ON_VIOLATION" = "true" ]; then
      echo -e "  ${RED}Checked $JAR_CHECKED class(es) — $JAR_FAILED violation(s)${NC}"
      SUMMARY_ROWS+="| \`$(basename "$JAR_FILE")\` | $JAR_CHECKED | ❌ Fail ($JAR_FAILED violation(s)) |\n"
    else
      echo -e "  ${YELLOW}Checked $JAR_CHECKED class(es) — $JAR_FAILED warning(s)${NC}"
      SUMMARY_ROWS+="| \`$(basename "$JAR_FILE")\` | $JAR_CHECKED | ⚠️ Warn ($JAR_FAILED violation(s)) |\n"
    fi
    FAILURE_DETAILS+="<details>\n<summary><code>$(basename "$JAR_FILE")</code> — $JAR_FAILED violation(s)</summary>\n\n"
    FAILURE_DETAILS+="| Class | Bytecode Version | Allowed |\n"
    FAILURE_DETAILS+="| --- | --- | --- |\n"
    FAILURE_DETAILS+="$JAR_VIOLATIONS"
    FAILURE_DETAILS+="\n</details>\n\n"
  else
    echo -e "  ${GREEN}Checked $JAR_CHECKED class(es) — OK${NC}"
    SUMMARY_ROWS+="| \`$(basename "$JAR_FILE")\` | $JAR_CHECKED | ✅ Pass |\n"
  fi
done

if [ "$HAS_FAILURES" -eq 1 ]; then
  echo ""
  if [ "$FAIL_ON_VIOLATION" = "true" ]; then
    echo -e "${RED}Bytecode version violations detected${NC}"
    exit 1
  else
    echo -e "${YELLOW}Bytecode version violations detected (report-only mode, not failing the build)${NC}"
  fi
fi
