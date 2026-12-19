// Seed the parser with Clang's declarations. An opaque-pointer call can
// otherwise compile despite having the wrong argument or result types.
#include "llvm/AsmParser/Parser.h"
#include "llvm/Bitcode/BitcodeWriter.h"
#include "llvm/IR/Instructions.h"
#include "llvm/IR/LLVMContext.h"
#include "llvm/IR/Module.h"
#include "llvm/IR/Verifier.h"
#include "llvm/IRReader/IRReader.h"
#include "llvm/Support/FileSystem.h"
#include "llvm/Support/MemoryBuffer.h"
#include "llvm/Support/SourceMgr.h"
#include "llvm/Support/raw_ostream.h"

using namespace llvm;

int main(int argc, char **argv) {
  if (argc != 4) {
    errs() << "expected wrappers.bc source.ll output.bc\n";
    return 1;
  }
  LLVMContext ctx;
  SMDiagnostic diag;
  auto wrappers = parseIRFile(argv[1], diag, ctx);
  if (!wrappers || wrappers->empty()) {
    diag.print(argv[0], errs());
    return 1;
  }
  Module module(argv[2], ctx);
  module.setTargetTriple(wrappers->getTargetTriple());
  module.setDataLayout(wrappers->getDataLayout());
  for (auto &fn : *wrappers) {
    if (!fn.getName().starts_with("c_") || fn.isDeclaration())
      continue;
    auto *decl = Function::Create(fn.getFunctionType(), Function::ExternalLinkage,
                                  fn.getName(), module);
    decl->setCallingConv(fn.getCallingConv());
    decl->setAttributes(fn.getAttributes());
  }
  auto input = MemoryBuffer::getFile(argv[2]);
  if (!input || parseAssemblyInto((*input)->getMemBufferRef(), &module, nullptr, diag)) {
    diag.print(argv[0], errs());
    return 1;
  }
  for (auto &fn : module) {
    // Match Clang target features so LLVM can inline across the module boundary.
    if (!fn.isDeclaration()) {
      const auto &model = *wrappers->begin();
      for (StringRef attr : {"target-cpu", "target-features", "tune-cpu"})
        if (model.hasFnAttribute(attr))
          fn.addFnAttr(model.getFnAttribute(attr));
    }
    for (auto &block : fn) {
      for (auto &instruction : block) {
        auto *call = dyn_cast<CallBase>(&instruction);
        if (!call)
          continue;
        auto *dest = dyn_cast<Function>(call->getCalledOperand());
        if (!dest || !dest->getName().starts_with("c_"))
          continue;
        if (!wrappers->getFunction(dest->getName()) ||
            call->getFunctionType() != dest->getFunctionType()) {
          errs() << argv[2] << ": incompatible import " << *call << "\n";
          return 1;
        }
        call->setCallingConv(dest->getCallingConv());
        call->setAttributes(dest->getAttributes());
      }
    }
  }
  for (auto it = module.begin(); it != module.end();) {
    auto &fn = *it++;
    if (fn.isDeclaration() && fn.use_empty() && fn.getName().starts_with("c_"))
      fn.eraseFromParent();
  }
  if (verifyModule(module, &errs()))
    return 1;
  std::error_code ec;
  raw_fd_ostream output(argv[3], ec, sys::fs::OF_None);
  if (ec) {
    errs() << ec.message() << "\n";
    return 1;
  }
  WriteBitcodeToFile(module, output);
}
