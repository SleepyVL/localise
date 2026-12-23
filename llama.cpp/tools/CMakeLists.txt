# dependencies

find_package(Threads REQUIRED)

# third-party

# ...

# flags

llama_add_compile_flags()

# tools

#Only the tools Localise uses
add_subdirectory(llama-bench)
if (LLAMA_BUILD_SERVER)
    add_subdirectory(${CMAKE_CURRENT_SOURCE_DIR}/../ui/apps/chat ${CMAKE_BINARY_DIR}/ui/apps/chat)
    add_subdirectory(server)
endif()
add_subdirectory(mtmd)
