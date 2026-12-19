// Discover C declarations using the public Clang AST. The generated source
// describes C calls only. Clang owns all target-dependent ABI decisions.
#include "clang/AST/ASTContext.h"
#include "clang/AST/Attr.h"
#include "clang/AST/Decl.h"
#include "clang/Frontend/ASTUnit.h"
#include "clang/Tooling/Tooling.h"
#include "llvm/Support/MemoryBuffer.h"
#include "llvm/Support/raw_ostream.h"

#include <fstream>
#include <map>
#include <set>
#include <string>
#include <vector>

using namespace clang;

static int error(const std::string &message) {
  llvm::errs() << "bindgen: " << message << "\n";
  return 1;
}

int main(int argc, char **argv) {
  if (argc != 4)
    return error("expected preprocessed-header imports header-name");
  auto input = llvm::MemoryBuffer::getFile(argv[1]);
  if (!input)
    return error(input.getError().message());
  auto ast = tooling::buildASTFromCodeWithArgs(
      (*input)->getBuffer(), {"-xc", "-std=gnu17", "-Wno-ignored-attributes"},
      "imports.c");
  if (!ast || ast->getDiagnostics().hasErrorOccurred())
    return error("cannot parse headers");
  auto &ctx = ast->getASTContext();
  std::map<std::string, FunctionDecl *> functions;
  std::map<std::string, const FunctionProtoType *> tails;
  std::map<std::string, RecordDecl *> records;
  for (Decl *decl : ctx.getTranslationUnitDecl()->decls()) {
    if (auto *fn = dyn_cast<FunctionDecl>(decl); fn && !fn->isImplicit())
      functions[fn->getNameAsString()] = fn;
    if (auto *td = dyn_cast<TypedefDecl>(decl))
      tails[td->getNameAsString()] = td->getUnderlyingType()->getAs<FunctionProtoType>();
    if (auto *record = dyn_cast<RecordDecl>(decl); record && record->isCompleteDefinition())
      records[record->getNameAsString()] = record;
  }

  auto &out = llvm::outs();
  out << "#include \"" << argv[3] << "\"\n#include <stddef.h>\n";
  std::ifstream manifest(argv[2]);
  if (!manifest)
    return error("cannot open imports");
  std::set<std::string> sized;
  std::string name;
  while (manifest >> name) {
    if (name == "field") {
      std::string type, member;
      if (!(manifest >> type >> member) || !records.count(type))
        return error("unknown record " + type);
      FieldDecl *found = nullptr;
      for (auto *field : records[type]->fields())
        if (field->getName() == member)
          found = field;
      if (!found || found->isBitField())
        return error("missing or non-addressable field " + member);
      const char *tag = records[type]->isUnion() ? "union " : "struct ";
      if (sized.insert(type).second)
        out << "size_t c_size_" << type << "(void) { return sizeof(" << tag << type << "); }\n";
      out << "void *c_" << type << "_" << member << "(" << tag << type
          << " *p) { return &p->" << member << "; }\n";
      continue;
    }
    if (name == "int_macro") {
      std::string macro;
      if (!(manifest >> macro))
        return error("missing macro");
      out << "int c_" << macro << "(int arg) { return " << macro << "(arg); }\n";
      continue;
    }
    if (name == "constant") {
      std::string constant;
      if (!(manifest >> constant))
        return error("missing constant");
      out << "int c_" << constant << "(void) { return " << constant << "; }\n";
      continue;
    }
    auto *fn = functions[name];
    if (!fn || !fn->getType()->isFunctionProtoType())
      return error("missing prototype for " + name);
    std::vector<QualType> args;
    for (auto *param : fn->parameters()) {
      auto type = param->getType();
      // GNU socket prototypes accept sockaddr pointers through transparent
      // unions. Pass the first supported C type and let Clang convert it.
      if (auto *record = type->getAsRecordDecl();
          record && record->hasAttr<TransparentUnionAttr>())
        type = (*record->field_begin())->getType();
      args.push_back(type);
    }
    // Variadic imports require an explicit C call shape, never guessed types.
    if (fn->isVariadic()) {
      auto *tail = tails["varargs_" + name];
      if (!tail || tail->isVariadic())
        return error("missing fixed varargs_" + name + " typedef");
      for (auto type : tail->param_types())
        args.push_back(type);
    }
    QualType result = fn->getReturnType();
    // Pass C records by address at the IR-facing boundary. The actual call
    // still uses the original by-value prototype, including struct returns.
    bool aggregate = result->isRecordType();
    std::string signature;
    llvm::raw_string_ostream sig(signature);
    sig << "c_" << name << "(";
    if (aggregate)
      ctx.getPointerType(result).print(sig, ctx.getPrintingPolicy(), "out");
    for (size_t i = 0; i < args.size(); ++i) {
      if (i || aggregate)
        sig << ", ";
      auto type = args[i];
      if (type->isRecordType())
        type = ctx.getPointerType(type);
      type.print(sig, ctx.getPrintingPolicy(), "a" + std::to_string(i));
    }
    if (args.empty() && !aggregate)
      sig << "void";
    sig << ")";
    QualType wrapperResult = aggregate ? QualType(ctx.VoidTy) : result;
    out << "__attribute__((always_inline)) ";
    wrapperResult.print(out, ctx.getPrintingPolicy(), signature);
    out << " { ";
    if (aggregate)
      out << "*out = ";
    else if (!result->isVoidType())
      out << "return ";
    // Call the discovered declaration even if a function-like macro shadows it.
    out << "(" << name << ")(";
    for (size_t i = 0; i < args.size(); ++i) {
      if (i)
        out << ", ";
      if (args[i]->isRecordType())
        out << "*";
      out << "a" << i;
    }
    out << "); }\n";
  }
}
